//! The local inventory: which versions are on this machine, and what they were
//! installed from.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::net;
use crate::paths;
use crate::platform;
use crate::version::Version;

/// What `pv install` recorded about the artifact a version came from.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArtifactRecord {
    pub version: String,
    pub platform: String,
    pub file: String,
    pub sha256: String,
    pub url: String,
    /// Unix seconds, for `pv doctor` and for humans reading the file.
    pub installed_at: u64,
    /// sha256 of each executable and shared object, keyed by path relative to
    /// the version directory.
    ///
    /// The artifact hash above covers the tarball, which says nothing about
    /// the tree once it is on disk — a modified `bin/php` verifies perfectly
    /// against a manifest. These are what let `pv doctor` speak about what is
    /// actually installed. Absent in records written by older versions of pv,
    /// which is why it defaults rather than failing to parse.
    #[serde(default)]
    pub files: BTreeMap<String, String>,
    /// The manifest's `build` for the artifact, when it carried one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    /// The FrankenPHP installed into this version as `bin/frankenphp`, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frankenphp: Option<FrankenphpRecord>,
}

/// What `pv install --frankenphp` recorded about the FrankenPHP it added.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FrankenphpRecord {
    pub version: String,
    /// The variant installed, such as "mercure-redis"; absent for the
    /// standard build.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variant: Option<String>,
    pub file: String,
    pub sha256: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

/// The token the build leaves in place of a prefix it cannot know.
pub const PREFIX_PLACEHOLDER: &str = "@PV_PREFIX@";

/// The ini pv points PHP at, and the directory for drop-in ini files.
pub fn ini_path(version: &Version) -> Result<PathBuf> {
    Ok(paths::version_dir(&version.to_string())?
        .join("etc")
        .join("php.ini"))
}

pub fn conf_dir(version: &Version) -> Result<PathBuf> {
    Ok(paths::version_dir(&version.to_string())?
        .join("etc")
        .join("conf.d"))
}

/// Point the shipped build helpers at where this version actually landed.
///
/// `php-config` and `phpize` are generated at build time with an absolute
/// prefix compiled into them. A relocatable tarball cannot carry that, so the
/// build writes a placeholder and this replaces it with the real directory —
/// which is the difference between `php-config --includes` naming headers that
/// exist and naming a directory on a machine the user has never seen.
pub fn rewrite_prefix(version: &Version) -> Result<()> {
    let root = paths::version_dir(&version.to_string())?;
    let prefix = root.to_string_lossy().to_string();

    for helper in ["bin/php-config", "bin/phpize", "etc/php.ini"] {
        let path = root.join(helper);
        let Ok(body) = std::fs::read_to_string(&path) else {
            continue;
        };
        if !body.contains(PREFIX_PLACEHOLDER) {
            continue;
        }
        let rewritten = body.replace(PREFIX_PLACEHOLDER, &prefix);
        std::fs::write(&path, rewritten)
            .with_context(|| format!("could not rewrite {}", path.display()))?;

        // php.ini is data; the helpers have to stay runnable.
        if helper.starts_with("bin/") {
            paths::make_executable(&path)?;
        }
    }
    Ok(())
}

/// Hash every executable and shared object in an installed tree.
///
/// Deliberately not the whole tree: `etc/php.ini` is meant to be edited, and
/// reporting a hand-tuned `memory_limit` as tampering would train people to
/// ignore the check.
pub fn hash_tree(version: &Version) -> Result<BTreeMap<String, String>> {
    let root = paths::version_dir(&version.to_string())?;
    let mut hashes = BTreeMap::new();
    for directory in ["bin", "lib", "frankenphp"] {
        let Ok(entries) = std::fs::read_dir(root.join(directory)) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
                continue;
            };
            // Like etc/php.ini, FrankenPHP's ini is meant to be edited.
            if directory == "frankenphp" && name.ends_with(".ini") {
                continue;
            }
            hashes.insert(format!("{directory}/{name}"), net::sha256_file(&path)?);
        }
    }
    Ok(hashes)
}

/// Recorded files whose contents no longer match, and those that have gone.
pub fn changed_files(version: &Version, record: &ArtifactRecord) -> Result<Vec<String>> {
    let root = paths::version_dir(&version.to_string())?;
    let mut changed = Vec::new();
    for (relative, expected) in &record.files {
        let path: &Path = Path::new(relative);
        let full = root.join(path);
        match full.is_file() {
            false => changed.push(format!("{relative} (missing)")),
            true if &net::sha256_file(&full)? != expected => changed.push(relative.clone()),
            true => {}
        }
    }
    Ok(changed)
}

/// Installed versions, oldest first.
///
/// A directory only counts when it holds a `bin/php`; a half-extracted or
/// hand-made directory is not a usable install and must not be listed as one.
pub fn installed() -> Result<Vec<Version>> {
    let dir = paths::versions_dir()?;
    let entries = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(err).with_context(|| format!("could not read {}", dir.display())),
    };

    let mut versions = Vec::new();
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let Ok(version) = name.parse::<Version>() else {
            continue;
        };
        if entry
            .path()
            .join("bin")
            .join(platform::exe("php"))
            .is_file()
        {
            versions.push(version);
        }
    }
    versions.sort();
    Ok(versions)
}

pub fn is_installed(version: &Version) -> Result<bool> {
    Ok(binary_path(version, "php")?.is_file())
}

/// The `bin` directory of an installed version.
pub fn bin_dir(version: &Version) -> Result<PathBuf> {
    Ok(paths::version_dir(&version.to_string())?.join("bin"))
}

/// Path to a command inside an installed version, whether or not it exists.
pub fn binary_path(version: &Version, command: &str) -> Result<PathBuf> {
    if command == "frankenphp" && FRANKENPHP_IN_OWN_DIR {
        return Ok(frankenphp_dir(version)?.join(platform::exe(command)));
    }
    Ok(paths::version_dir(&version.to_string())?
        .join("bin")
        .join(platform::exe(command)))
}

/// On Windows, FrankenPHP is a folder of its own, `frankenphp\` in the
/// version: frankenphp.exe has to sit beside the thread-safe php8ts.dll, its
/// DLLs and its own `ext\`, none of which can share `bin\`, which holds the
/// non-thread-safe PHP (and on Windows on Arm, arm64 DLLs the x64 FrankenPHP
/// cannot load). Elsewhere it is one static binary in `bin/`.
pub const FRANKENPHP_IN_OWN_DIR: bool = cfg!(windows);

/// The version's FrankenPHP folder (Windows).
pub fn frankenphp_dir(version: &Version) -> Result<PathBuf> {
    Ok(paths::version_dir(&version.to_string())?.join("frankenphp"))
}

/// The php.ini FrankenPHP reads on Windows, in place of `etc\php.ini`, whose
/// extensions are the non-thread-safe ones.
pub fn frankenphp_ini(version: &Version) -> Result<PathBuf> {
    Ok(frankenphp_dir(version)?.join("php-frankenphp.ini"))
}

/// Commands an installed version actually provides.
pub fn commands(version: &Version) -> Result<Vec<String>> {
    let bin = paths::version_dir(&version.to_string())?.join("bin");
    let entries = match std::fs::read_dir(&bin) {
        Ok(entries) => entries,
        Err(_) => return Ok(Vec::new()),
    };
    let mut names: Vec<String> = entries
        .filter_map(|entry| entry.ok())
        .filter(|entry| entry.path().is_file())
        .filter_map(|entry| {
            let file = entry.file_name();
            platform::command_name(file.to_str()?).map(str::to_string)
        })
        .collect();
    if FRANKENPHP_IN_OWN_DIR && binary_path(version, "frankenphp")?.is_file() {
        names.push("frankenphp".to_string());
    }
    names.sort();
    names.dedup();
    Ok(names)
}

pub fn read_record(version: &Version) -> Result<Option<ArtifactRecord>> {
    let path = paths::artifact_record(&version.to_string())?;
    match std::fs::read_to_string(&path) {
        Ok(raw) => Ok(serde_json::from_str(&raw).ok()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err).with_context(|| format!("could not read {}", path.display())),
    }
}

pub fn write_record(version: &Version, record: &ArtifactRecord) -> Result<()> {
    let path = paths::artifact_record(&version.to_string())?;
    let body = serde_json::to_string_pretty(record)?;
    std::fs::write(&path, format!("{body}\n"))
        .with_context(|| format!("could not write {}", path.display()))
}

pub fn now_unix() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn remove(version: &Version) -> Result<()> {
    let dir = paths::version_dir(&version.to_string())?;
    std::fs::remove_dir_all(&dir).with_context(|| format!("could not remove {}", dir.display()))
}
