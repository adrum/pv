//! FrankenPHP, installed into a PHP version as `bin/frankenphp`.
//!
//! FrankenPHP links PHP in, so each build carries exactly one PHP. pv builds
//! one for every PHP release it builds a runtime for, in the same wave, so
//! `pv install 8.4 --frankenphp` puts a FrankenPHP running exactly that PHP
//! next to its `php` and `php-fpm`. From there it is just another command in
//! the version: `pv which frankenphp`, `pv run frankenphp`, the shim, and
//! `.php-version` all treat it the way they treat `php-fpm`.
//!
//! The binary goes in `bin/`; its LICENSE, README and third-party licenses in
//! `share/frankenphp/`. On Windows it is a folder, `frankenphp\`, with the
//! thread-safe PHP DLLs and extensions it needs and its own php.ini.

use anyhow::{Context, Result, bail};

use crate::exit::{self, Failed};
use crate::installs::{self, FrankenphpRecord};
use crate::manifest::Manifest;
use crate::version::Version;
use crate::{archive, net, paths, platform};

/// The oldest PHP line FrankenPHP supports.
pub const MIN_LINE: (u64, u64) = (8, 2);

pub struct Outcome {
    /// The FrankenPHP version now installed.
    pub version: String,
    /// The platform whose build was installed; on Windows on Arm, the x64
    /// one, which runs under emulation.
    pub platform: String,
    /// The variant now installed; `None` for the standard build.
    pub variant: Option<String>,
    pub changed: bool,
}

/// `standard` is the plain build; any other name is a variant the manifest
/// may publish, such as `mercure-redis`.
pub fn parse_variant(name: &str) -> Result<Option<String>> {
    match name {
        "" | "standard" => Ok(None),
        name if name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-') =>
        {
            Ok(Some(name.to_string()))
        }
        name => Err(Failed::new(
            exit::USAGE,
            format!("`{name}` is not a FrankenPHP variant, such as standard or mercure-redis"),
        )),
    }
}

/// How a variant reads in messages: "FrankenPHP" or "FrankenPHP (mercure-redis)".
pub fn describe(variant: Option<&str>) -> String {
    match variant {
        None => "FrankenPHP".to_string(),
        Some(variant) => format!("FrankenPHP ({variant})"),
    }
}

/// Why there is no FrankenPHP for `version`, as an error a user can act on.
pub fn not_published(
    manifest: &Manifest,
    version: &Version,
    platform: &str,
    variant: Option<&str>,
) -> anyhow::Error {
    let line = version.line();
    if line < MIN_LINE {
        return Failed::new(
            exit::NOT_PUBLISHED,
            format!(
                "FrankenPHP supports PHP {}.{} and newer, and this is PHP {version}",
                MIN_LINE.0, MIN_LINE.1
            ),
        );
    }
    let same_line: Vec<String> = manifest
        .frankenphp_versions(platform, variant)
        .into_iter()
        .filter(|candidate| candidate.line() == line)
        .map(|candidate| candidate.to_string())
        .collect();
    let hint = if same_line.is_empty() {
        format!(
            "none is published for PHP {}.{} on {platform} yet",
            line.0, line.1
        )
    } else {
        format!("PHP versions with one: {}", same_line.join(", "))
    };
    Failed::new(
        exit::NOT_PUBLISHED,
        format!(
            "no {} is published for PHP {version} on {platform} — {hint}",
            describe(variant)
        ),
    )
}

/// Install the FrankenPHP built for `version` into it. The caller holds the
/// version's lock and has installed the runtime.
pub fn install(
    manifest: &Manifest,
    version: &Version,
    platforms: &[String],
    variant: Option<&str>,
    force: bool,
) -> Result<Outcome> {
    let preferred = platforms.first().map(String::as_str).unwrap_or_default();
    let (platform, artifact) = manifest
        .frankenphp_artifact_any(version, platforms, variant)
        .ok_or_else(|| not_published(manifest, version, preferred, variant))?;
    let platform = platform.to_string();
    let expected = artifact.verified_sha256()?;
    let frankenphp = artifact
        .frankenphp
        .clone()
        .unwrap_or_else(|| "unknown".into());
    let binary = installs::binary_path(version, "frankenphp")?;

    let mut record = installs::read_record(version)?
        .with_context(|| format!("PHP {version} has no install record — reinstall it first"))?;
    if !force
        && binary.is_file()
        && record
            .frankenphp
            .as_ref()
            .is_some_and(|installed| installed.sha256 == expected)
    {
        return Ok(Outcome {
            version: frankenphp,
            platform: platform.clone(),
            variant: variant.map(str::to_string),
            changed: false,
        });
    }

    // Reuse a cached tarball only when it hashes to what the manifest says.
    let cached = paths::cache_dir()?.join(&artifact.file);
    let downloaded = if cached.is_file() && net::sha256_file(&cached)? == expected {
        eprintln!("  using cached {}", artifact.file);
        expected.to_string()
    } else {
        let _ = std::fs::remove_file(&cached);
        net::download(&artifact.url, &cached, artifact.size)?
    };
    if downloaded != expected {
        let _ = std::fs::remove_file(&cached);
        return Err(Failed::new(
            exit::VERIFICATION,
            format!(
                "{} does not match the manifest — expected sha256 {expected}, got \
                 {downloaded}. FrankenPHP was not installed.",
                artifact.file
            ),
        ));
    }

    let staging = paths::versions_dir()?.join(format!(".{version}.frankenphp.incoming"));
    let _ = std::fs::remove_dir_all(&staging);
    archive::extract_stripped(&cached, &staging)?;
    let placed = if installs::FRANKENPHP_IN_OWN_DIR {
        place_folder(version, &staging, &artifact.file)
    } else {
        place_binary(version, &staging, &binary, &artifact.file)
    };
    let _ = std::fs::remove_dir_all(&staging);
    placed?;

    record.frankenphp = Some(FrankenphpRecord {
        version: frankenphp.clone(),
        variant: variant.map(str::to_string),
        file: artifact.file.clone(),
        sha256: expected.to_string(),
        url: artifact.url.clone(),
        build: artifact.build.clone(),
    });
    // bin/frankenphp is now part of the tree doctor checks.
    record.files = installs::hash_tree(version)?;
    installs::write_record(version, &record)?;

    Ok(Outcome {
        version: frankenphp,
        platform,
        variant: variant.map(str::to_string),
        changed: true,
    })
}

/// Unix: the one static binary into `bin/`, its documents into
/// `share/frankenphp/`.
fn place_binary(
    version: &Version,
    staging: &std::path::Path,
    binary: &std::path::Path,
    file: &str,
) -> Result<()> {
    let exe = platform::exe("frankenphp");
    if !staging.join(&exe).is_file() {
        bail!("{file} does not contain a frankenphp binary — it is not a pv FrankenPHP build");
    }
    // The documents first, the binary last: until bin/frankenphp exists,
    // nothing treats this version as having FrankenPHP.
    let share = paths::version_dir(&version.to_string())?
        .join("share")
        .join("frankenphp");
    let _ = std::fs::remove_dir_all(&share);
    paths::ensure_dir(share.parent().expect("share has a parent"))?;
    std::fs::rename(staging.join(&exe), binary)
        .with_context(|| format!("could not install {}", binary.display()))?;
    std::fs::rename(staging, &share)
        .with_context(|| format!("could not install {}", share.display()))?;
    Ok(())
}

/// Windows: the tarball's `frankenphp\` folder becomes the version's, with
/// its ini pointed at where it landed. See `installs::FRANKENPHP_IN_OWN_DIR`.
fn place_folder(version: &Version, staging: &std::path::Path, file: &str) -> Result<()> {
    let folder = staging.join("frankenphp");
    if !folder.join(platform::exe("frankenphp")).is_file() {
        bail!(
            "{file} does not contain frankenphp\\frankenphp.exe — it is not a pv FrankenPHP build for Windows"
        );
    }
    let ini = folder.join("php-frankenphp.ini");
    let prefix = paths::version_dir(&version.to_string())?;
    let body = std::fs::read_to_string(&ini)
        .with_context(|| format!("{file} has no frankenphp\\php-frankenphp.ini"))?;
    std::fs::write(
        &ini,
        body.replace(installs::PREFIX_PLACEHOLDER, &prefix.to_string_lossy()),
    )
    .with_context(|| format!("could not write {}", ini.display()))?;

    let target = installs::frankenphp_dir(version)?;
    let _ = std::fs::remove_dir_all(&target);
    std::fs::rename(&folder, &target)
        .with_context(|| format!("could not install {}", target.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest() -> Manifest {
        Manifest::parse(
            r#"{"frankenphp": {"8.4.28": {"darwin-arm64":
                {"file": "f", "url": "u", "sha256": "s", "frankenphp": "1.14.0"}}}}"#,
        )
        .unwrap()
    }

    #[test]
    fn standard_is_the_plain_build() {
        assert_eq!(parse_variant("standard").unwrap(), None);
        assert_eq!(
            parse_variant("mercure-redis").unwrap().as_deref(),
            Some("mercure-redis")
        );
        assert!(parse_variant("Mercure Redis").is_err());
    }

    #[test]
    fn says_frankenphp_needs_php_8_2() {
        let error = not_published(&manifest(), &Version::new(8, 1, 34), "darwin-arm64", None);
        assert!(error.to_string().contains("8.2 and newer"), "{error}");
        assert_eq!(exit::code_for(&error), exit::NOT_PUBLISHED);
    }

    #[test]
    fn names_the_patches_of_the_line_that_have_one() {
        let error = not_published(&manifest(), &Version::new(8, 4, 27), "darwin-arm64", None);
        assert!(error.to_string().contains("8.4.28"), "{error}");
        let error = not_published(&manifest(), &Version::new(8, 5, 13), "darwin-arm64", None);
        assert!(error.to_string().contains("none is published"), "{error}");
    }
}
