//! Downloading, verifying and unpacking a PHP.

use anyhow::{Context, Result, bail};

use crate::config::Config;
use crate::exit::{self, Failed};
use crate::installs::{self, ArtifactRecord};
use crate::manifest::Manifest;
use crate::net;
use crate::paths;
use crate::version::{Selector, Version};
use crate::{archive, frankenphp, lock, platform, shims};

pub struct Outcome {
    pub version: Version,
    /// False when the requested version was already installed from the same
    /// artifact and nothing was downloaded.
    pub changed: bool,
    /// True when a different build of the same version was replaced.
    pub replaced: bool,
    /// The manifest's description of the build now installed, if it has one.
    pub build: Option<String>,
    /// The platform whose build was installed, and whether it is this
    /// machine's own rather than one it runs under emulation.
    pub platform: String,
    pub native: bool,
    /// The FrankenPHP installed into the version, when one was asked for or
    /// carried over from the build this replaced.
    pub frankenphp: Option<frankenphp::Outcome>,
}

/// Install a PHP, and with `with_frankenphp` the FrankenPHP built for it:
/// `Some(None)` for the standard build, `Some(Some(variant))` for a variant.
pub fn install(
    selector: &Selector,
    force: bool,
    with_frankenphp: Option<Option<String>>,
) -> Result<Outcome> {
    let config = Config::load()?;
    let platforms = platform::candidates()?;
    let manifest = Manifest::fetch(&config.manifest_url())?;

    let available = manifest.php_versions_any(&platforms);
    let platform = &platforms[0];
    let Some(version) = selector.best(&available) else {
        return Err(Failed::new(
            exit::NOT_PUBLISHED,
            format!(
                "no published PHP {selector} for {platform} — run `pv list --remote` to \
                 see what is available"
            ),
        ));
    };
    // The native build when there is one, else one this machine emulates.
    let (platform, artifact) = manifest.php_artifact_any(&version, &platforms)?;
    let platform = platform.to_string();
    let native = platform == platforms[0];
    let expected = artifact.verified_sha256()?;
    // Refuse before downloading anything when the FrankenPHP asked for does
    // not exist, rather than installing the PHP and then failing.
    if let Some(variant) = &with_frankenphp
        && manifest
            .frankenphp_artifact_any(&version, &platforms, variant.as_deref())
            .is_none()
    {
        return Err(frankenphp::not_published(
            &manifest,
            &version,
            &platforms[0],
            variant.as_deref(),
        ));
    }

    // Everything below writes to paths derived from the version — the cache
    // entry, the staging tree, the version directory itself — so one holder
    // at a time, per version.
    let _lock = lock::acquire(
        &paths::versions_dir()?,
        &version.to_string(),
        &format!("installing PHP {version}"),
    )?;

    // A FrankenPHP already in the version is kept across a new build of it:
    // the swap below replaces the whole tree, binary included.
    let kept_frankenphp: Option<Option<String>> = installs::read_record(&version)?
        .and_then(|record| record.frankenphp)
        .map(|frankenphp| frankenphp.variant);

    if !force
        && installs::is_installed(&version)?
        && let Some(record) = installs::read_record(&version)?
        && record.sha256 == expected
    {
        let frankenphp = if let Some(variant) = &with_frankenphp {
            let outcome =
                frankenphp::install(&manifest, &version, &platforms, variant.as_deref(), force)?;
            shims::sync()?;
            Some(outcome)
        } else {
            None
        };
        return Ok(Outcome {
            version,
            changed: false,
            replaced: false,
            build: artifact.build.clone(),
            platform,
            native,
            frankenphp,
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
                 {downloaded}. Nothing was installed.",
                artifact.file
            ),
        ));
    }

    let target = paths::version_dir(&version.to_string())?;
    let staging = paths::versions_dir()?.join(format!(".{version}.incoming"));
    let _ = std::fs::remove_dir_all(&staging);
    archive::extract_stripped(&cached, &staging)?;

    let php = platform::exe("php");
    if !staging.join("bin").join(&php).is_file() {
        let _ = std::fs::remove_dir_all(&staging);
        bail!(
            "{} does not contain bin/{php} — the artifact is not a pv PHP build",
            artifact.file
        );
    }

    // A different build of the same version, not a --force reinstall of the
    // one already there.
    let replaced = installs::read_record(&version)?.is_some_and(|record| record.sha256 != expected);

    // Swap late, so a failure above leaves the previous install untouched.
    if target.exists() {
        let previous = paths::versions_dir()?.join(format!(".{version}.previous"));
        let _ = std::fs::remove_dir_all(&previous);
        std::fs::rename(&target, &previous)
            .with_context(|| format!("could not move the existing {version} aside"))?;
        let result = std::fs::rename(&staging, &target);
        if result.is_err() {
            let _ = std::fs::rename(&previous, &target);
            result.with_context(|| format!("could not install {version}"))?;
        }
        let _ = std::fs::remove_dir_all(&previous);
    } else {
        std::fs::rename(&staging, &target)
            .with_context(|| format!("could not install {version} into {}", target.display()))?;
    }

    // php-config and phpize bake their prefix in at build time, so the build
    // ships a placeholder and the real path is only knowable here. Without
    // this they hand a compiler include flags pointing at the build host, and
    // PIE, pecl and anything else that builds an extension gets nonsense.
    installs::rewrite_prefix(&version)?;

    installs::write_record(
        &version,
        &ArtifactRecord {
            version: version.to_string(),
            platform: platform.clone(),
            file: artifact.file.clone(),
            sha256: expected.to_string(),
            url: artifact.url.clone(),
            installed_at: installs::now_unix(),
            // Recorded from the tree as extracted, so doctor can later speak
            // about what is installed rather than about the tarball it came in.
            files: installs::hash_tree(&version)?,
            build: artifact.build.clone(),
            frankenphp: None,
        },
    )?;

    let frankenphp = if let Some(variant) = &with_frankenphp {
        Some(frankenphp::install(
            &manifest,
            &version,
            &platforms,
            variant.as_deref(),
            force,
        )?)
    } else if let Some(variant) = &kept_frankenphp {
        // Carried over rather than asked for: losing it is worth a warning,
        // not a failed install of the PHP itself.
        match frankenphp::install(&manifest, &version, &platforms, variant.as_deref(), force) {
            Ok(outcome) => Some(outcome),
            Err(error) => {
                eprintln!(
                    "warning: kept PHP {version} but could not reinstall its FrankenPHP: {error:#}"
                );
                None
            }
        }
    } else {
        None
    };

    shims::sync()?;

    Ok(Outcome {
        version,
        changed: true,
        replaced,
        build: artifact.build.clone(),
        platform,
        native,
        frankenphp,
    })
}
