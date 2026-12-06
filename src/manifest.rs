//! The release manifest: every published artifact with its sha256.
//!
//! ```json
//! {
//!   "schema": 1,
//!   "php": {
//!     "8.4.3": {
//!       "darwin-arm64": {
//!         "file": "php-8.4.3-darwin-arm64.tar.gz",
//!         "url": "https://…/php-8.4.3-darwin-arm64.tar.gz",
//!         "sha256": "…",
//!         "size": 41231234,
//!         "build": "pv build 2026-11-01"
//!       }
//!     }
//!   },
//!   "pv": { "0.1.0": { "darwin-arm64": { … } } },
//!   "frankenphp": {
//!     "8.4.28": { "darwin-arm64": { …, "frankenphp": "1.14.0" } }
//!   },
//!   "frankenphp_variants": { "mercure-redis": { "8.4.28": { … } } }
//! }
//! ```
//!
//! Integrity checking here **fails closed**. An entry with a missing, empty or
//! malformed hash is an error — never a reason to skip verification. Guarding
//! the check with "if a hash is present" is a one-line change that quietly
//! disables integrity for every malformed entry.
//!
//! Be clear-eyed about what this buys: the hash ships inside the manifest it
//! protects, so anyone able to rewrite the manifest rewrites both. It defends
//! the artifact given a trustworthy manifest — tamper evidence independent of
//! the hosting account needs a signed manifest, which is a later step.

use std::collections::BTreeMap;

use anyhow::{Context, Result, bail};
use serde::Deserialize;

use crate::exit::{self, Failed};
use crate::net;
use crate::version::Version;

#[derive(Debug, Clone, Deserialize)]
pub struct Artifact {
    pub file: String,
    pub url: String,
    pub sha256: String,
    #[serde(default)]
    pub size: Option<u64>,
    /// Which build of the version this is, such as "php.net build 8.4.27-1".
    /// A rebuild keeps the version number, so this is what tells two builds
    /// apart. Absent from entries published before builds were recorded.
    #[serde(default)]
    pub build: Option<String>,
    /// For a FrankenPHP build, the FrankenPHP version it is.
    #[serde(default)]
    pub frankenphp: Option<String>,
}

impl Artifact {
    /// The hash, or an error explaining that the entry cannot be trusted.
    pub fn verified_sha256(&self) -> Result<&str> {
        let sha = self.sha256.trim();
        if sha.is_empty() {
            return Err(Failed::new(
                exit::VERIFICATION,
                format!(
                    "the manifest entry for {} has no sha256 — refusing to install an \
                     unverifiable artifact",
                    self.file
                ),
            ));
        }
        if sha.len() != 64 || !sha.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(Failed::new(
                exit::VERIFICATION,
                format!(
                    "the manifest entry for {} has a malformed sha256 (`{sha}`) — refusing \
                     to install an unverifiable artifact",
                    self.file
                ),
            ));
        }
        Ok(sha)
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Manifest {
    pub schema: Option<u32>,
    /// version → platform → artifact
    pub php: BTreeMap<String, BTreeMap<String, Artifact>>,
    /// pv's own releases, for `pv self-update`.
    pub pv: BTreeMap<String, BTreeMap<String, Artifact>>,
    /// PHP version → platform → the FrankenPHP built against that exact PHP,
    /// which installs into the version as `bin/frankenphp`.
    #[serde(deserialize_with = "lenient_builds")]
    pub frankenphp: BTreeMap<String, BTreeMap<String, Artifact>>,
    /// The same, per variant: builds with extra Caddy modules.
    #[serde(deserialize_with = "lenient_variants")]
    pub frankenphp_variants: BTreeMap<String, BTreeMap<String, BTreeMap<String, Artifact>>>,
}

type Builds = BTreeMap<String, BTreeMap<String, Artifact>>;

/// FrankenPHP entries pv can read, skipping the rest.
///
/// FrankenPHP is an optional extra to a PHP, so an entry in a layout this
/// build does not know (an older one was published briefly) must not make
/// the whole manifest unreadable and take `pv install 8.4` down with it. An
/// entry that is skipped is one pv will not offer, which fails closed.
fn builds_from(value: serde_json::Value) -> Builds {
    let serde_json::Value::Object(versions) = value else {
        return Builds::new();
    };
    versions
        .into_iter()
        .filter_map(|(version, platforms)| Some((version, serde_json::from_value(platforms).ok()?)))
        .collect()
}

fn lenient_builds<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Builds, D::Error> {
    Ok(builds_from(serde_json::Value::deserialize(deserializer)?))
}

fn lenient_variants<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<BTreeMap<String, Builds>, D::Error> {
    let serde_json::Value::Object(variants) = serde_json::Value::deserialize(deserializer)? else {
        return Ok(BTreeMap::new());
    };
    Ok(variants
        .into_iter()
        .map(|(variant, builds)| (variant, builds_from(builds)))
        .collect())
}

/// Manifest schema this build understands.
pub const SUPPORTED_SCHEMA: u32 = 1;

impl Manifest {
    pub fn fetch(url: &str) -> Result<Self> {
        let body = net::fetch_text(url)
            .with_context(|| format!("could not fetch the pv manifest from {url}"))?;
        Self::parse(&body).with_context(|| format!("the manifest at {url} is not usable"))
    }

    pub fn parse(body: &str) -> Result<Self> {
        let manifest: Manifest = serde_json::from_str(body)?;
        if let Some(schema) = manifest.schema
            && schema > SUPPORTED_SCHEMA
        {
            bail!(
                "this manifest uses schema {schema} and pv understands {SUPPORTED_SCHEMA} — \
                 run `pv self-update`"
            );
        }
        Ok(manifest)
    }

    /// Versions published for a platform, oldest first.
    pub fn php_versions(&self, platform: &str) -> Vec<Version> {
        let mut versions: Vec<Version> = self
            .php
            .iter()
            .filter(|(_, builds)| builds.contains_key(platform))
            .filter_map(|(version, _)| version.parse().ok())
            .collect();
        versions.sort();
        versions
    }

    pub fn php_artifact(&self, version: &Version, platform: &str) -> Result<&Artifact> {
        let builds = self.php.get(&version.to_string()).ok_or_else(|| {
            Failed::new(
                exit::NOT_PUBLISHED,
                format!("PHP {version} is not published — run `pv list --remote` to see what is"),
            )
        })?;
        builds.get(platform).ok_or_else(|| {
            let available: Vec<&str> = builds.keys().map(String::as_str).collect();
            Failed::new(
                exit::NOT_PUBLISHED,
                format!(
                    "PHP {version} is not published for {platform} — published for: {}",
                    available.join(", ")
                ),
            )
        })
    }

    /// The versions published for any of `platforms`.
    pub fn php_versions_any(&self, platforms: &[String]) -> Vec<Version> {
        let mut versions: Vec<Version> = platforms
            .iter()
            .flat_map(|platform| self.php_versions(platform))
            .collect();
        versions.sort();
        versions.dedup();
        versions
    }

    /// The build of `version` for the first of `platforms` that has one, and
    /// which platform that was.
    pub fn php_artifact_any<'a>(
        &self,
        version: &Version,
        platforms: &'a [String],
    ) -> Result<(&'a str, &Artifact)> {
        for platform in platforms {
            if let Ok(artifact) = self.php_artifact(version, platform) {
                return Ok((platform, artifact));
            }
        }
        // None has it: the error for the preferred one says what is published.
        let preferred = platforms.first().map(String::as_str).unwrap_or_default();
        self.php_artifact(version, preferred)
            .map(|artifact| (preferred, artifact))
    }

    /// PHP version → platform → artifact, for the standard build (`None`)
    /// or a variant.
    fn frankenphp_builds(
        &self,
        variant: Option<&str>,
    ) -> Option<&BTreeMap<String, BTreeMap<String, Artifact>>> {
        match variant {
            None => Some(&self.frankenphp),
            Some(variant) => self.frankenphp_variants.get(variant),
        }
    }

    /// The FrankenPHP built against exactly this PHP, for a platform.
    pub fn frankenphp_artifact(
        &self,
        version: &Version,
        platform: &str,
        variant: Option<&str>,
    ) -> Option<&Artifact> {
        self.frankenphp_builds(variant)?
            .get(&version.to_string())?
            .get(platform)
    }

    /// The FrankenPHP for this PHP from the first of `platforms` that has
    /// one, and which platform that was: native first, then one this machine
    /// runs under emulation (x64 FrankenPHP on Windows on Arm).
    pub fn frankenphp_artifact_any<'a>(
        &self,
        version: &Version,
        platforms: &'a [String],
        variant: Option<&str>,
    ) -> Option<(&'a str, &Artifact)> {
        platforms.iter().find_map(|platform| {
            self.frankenphp_artifact(version, platform, variant)
                .map(|artifact| (platform.as_str(), artifact))
        })
    }

    /// The variants published for this PHP and platform, by name.
    pub fn frankenphp_variants_for(&self, version: &Version, platform: &str) -> Vec<&str> {
        self.frankenphp_variants
            .keys()
            .filter(|variant| {
                self.frankenphp_artifact(version, platform, Some(variant))
                    .is_some()
            })
            .map(String::as_str)
            .collect()
    }

    /// PHP versions with a FrankenPHP build for a platform, oldest first.
    pub fn frankenphp_versions(&self, platform: &str, variant: Option<&str>) -> Vec<Version> {
        let Some(builds) = self.frankenphp_builds(variant) else {
            return Vec::new();
        };
        let mut versions: Vec<Version> = builds
            .iter()
            .filter(|(_, builds)| builds.contains_key(platform))
            .filter_map(|(version, _)| version.parse().ok())
            .collect();
        versions.sort();
        versions
    }

    /// Newest pv release for a platform, if any.
    pub fn newest_pv(&self, platform: &str) -> Option<(Version, &Artifact)> {
        self.pv
            .iter()
            .filter_map(|(version, builds)| {
                Some((version.parse::<Version>().ok()?, builds.get(platform)?))
            })
            .max_by_key(|(version, _)| *version)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BODY: &str = r#"{
      "schema": 1,
      "php": {
        "8.4.3": {
          "darwin-arm64": {
            "file": "php-8.4.3-darwin-arm64.tar.gz",
            "url": "https://example.test/php-8.4.3-darwin-arm64.tar.gz",
            "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
          }
        },
        "8.2.20": {
          "linux-x86_64": {
            "file": "php-8.2.20-linux-x86_64.tar.gz",
            "url": "https://example.test/php-8.2.20-linux-x86_64.tar.gz",
            "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
          }
        }
      }
    }"#;

    #[test]
    fn lists_only_versions_built_for_the_platform() {
        let manifest = Manifest::parse(BODY).unwrap();
        assert_eq!(
            manifest.php_versions("darwin-arm64"),
            vec![Version::new(8, 4, 3)]
        );
        assert!(manifest.php_versions("linux-arm64").is_empty());
    }

    #[test]
    fn missing_platform_build_names_what_exists() {
        let manifest = Manifest::parse(BODY).unwrap();
        let error = manifest
            .php_artifact(&Version::new(8, 4, 3), "linux-arm64")
            .unwrap_err()
            .to_string();
        assert!(error.contains("darwin-arm64"), "{error}");
    }

    #[test]
    fn verification_fails_closed_on_a_bad_hash() {
        let artifact = |sha: &str| Artifact {
            build: None,
            file: "php-8.4.3-darwin-arm64.tar.gz".into(),
            url: "https://example.test/x".into(),
            sha256: sha.into(),
            size: None,
            frankenphp: None,
        };
        assert!(artifact("").verified_sha256().is_err());
        assert!(artifact("   ").verified_sha256().is_err());
        assert!(artifact("abc123").verified_sha256().is_err());
        assert!(artifact(&"z".repeat(64)).verified_sha256().is_err());
        assert!(artifact(&"a".repeat(64)).verified_sha256().is_ok());
    }

    #[test]
    fn an_entry_without_a_hash_field_does_not_parse() {
        let body = r#"{"php":{"8.4.3":{"darwin-arm64":{"file":"x","url":"y"}}}}"#;
        assert!(Manifest::parse(body).is_err());
    }

    #[test]
    fn finds_the_frankenphp_built_for_an_exact_php() {
        let body = r#"{
          "frankenphp": {
            "8.4.28": {"darwin-arm64": {"file": "a", "url": "u", "sha256": "s", "frankenphp": "1.14.0"}},
            "8.5.13": {"linux-x86_64": {"file": "b", "url": "u", "sha256": "s", "frankenphp": "1.14.0"}}
          }
        }"#;
        let manifest = Manifest::parse(body).unwrap();
        let found = manifest
            .frankenphp_artifact(&Version::new(8, 4, 28), "darwin-arm64", None)
            .unwrap();
        assert_eq!(found.frankenphp.as_deref(), Some("1.14.0"));
        assert!(
            manifest
                .frankenphp_artifact(&Version::new(8, 4, 27), "darwin-arm64", None)
                .is_none()
        );
        assert_eq!(
            manifest.frankenphp_versions("darwin-arm64", None),
            vec![Version::new(8, 4, 28)]
        );
    }

    #[test]
    fn variants_are_kept_apart_from_the_standard_build() {
        let body = r#"{
          "frankenphp": {"8.4.28": {"darwin-arm64": {"file": "a", "url": "u", "sha256": "s"}}},
          "frankenphp_variants": {"mercure-redis": {
            "8.4.28": {"darwin-arm64": {"file": "b", "url": "u", "sha256": "s"}}
          }}
        }"#;
        let manifest = Manifest::parse(body).unwrap();
        let version = Version::new(8, 4, 28);
        let variant = manifest
            .frankenphp_artifact(&version, "darwin-arm64", Some("mercure-redis"))
            .unwrap();
        assert_eq!(variant.file, "b");
        assert!(
            manifest
                .frankenphp_artifact(&version, "darwin-arm64", Some("other"))
                .is_none()
        );
        assert_eq!(
            manifest.frankenphp_variants_for(&version, "darwin-arm64"),
            vec!["mercure-redis"]
        );
        assert!(
            manifest
                .frankenphp_variants_for(&version, "linux-x86_64")
                .is_empty()
        );
    }

    #[test]
    fn frankenphp_entries_in_another_layout_are_skipped_not_fatal() {
        // The per-line layout published briefly before the current one.
        let body = r#"{
          "php": {"8.4.28": {"darwin-arm64": {"file": "p", "url": "u", "sha256": "s"}}},
          "frankenphp": {
            "1.14.0": {"8.4": {"linux-x86_64": {"file": "old", "url": "u", "sha256": "s"}}},
            "8.4.28": {"darwin-arm64": {"file": "new", "url": "u", "sha256": "s"}}
          },
          "frankenphp_variants": {"mercure-redis": {"1.14.0": {"8.4": {}}}}
        }"#;
        let manifest = Manifest::parse(body).unwrap();
        assert_eq!(
            manifest.php_versions("darwin-arm64"),
            vec![Version::new(8, 4, 28)]
        );
        let version = Version::new(8, 4, 28);
        assert_eq!(
            manifest
                .frankenphp_artifact(&version, "darwin-arm64", None)
                .unwrap()
                .file,
            "new"
        );
        assert!(
            manifest
                .frankenphp_variants_for(&version, "darwin-arm64")
                .is_empty()
        );
    }

    #[test]
    fn frankenphp_falls_back_to_an_emulated_platform() {
        let body = r#"{
          "frankenphp": {"8.4.28": {"windows-x86_64": {"file": "x", "url": "u", "sha256": "s"}}}
        }"#;
        let manifest = Manifest::parse(body).unwrap();
        let version = Version::new(8, 4, 28);
        let platforms = vec!["windows-arm64".to_string(), "windows-x86_64".to_string()];
        let (platform, artifact) = manifest
            .frankenphp_artifact_any(&version, &platforms, None)
            .unwrap();
        assert_eq!((platform, artifact.file.as_str()), ("windows-x86_64", "x"));
        assert!(
            manifest
                .frankenphp_artifact_any(&version, &platforms[..1], None)
                .is_none()
        );
    }

    #[test]
    fn a_newer_schema_asks_for_an_update() {
        let body = r#"{"schema": 99, "php": {}}"#;
        let error = Manifest::parse(body).unwrap_err().to_string();
        assert!(error.contains("pv self-update"), "{error}");
    }
}
