use std::{error::Error, time::Duration};

use semver::Version;
use serde::Deserialize;

const REPOSITORY: &str = "gnomera40/EZShare-Android";
const PAGE_SIZE: usize = 100;
const MAX_RELEASE_PAGES: usize = 10;
const MAX_RESPONSE_BYTES: u64 = 4 * 1024 * 1024;

#[derive(Clone, Copy)]
pub enum Platform {
    Android,
    Windows,
}

impl Platform {
    fn tag_prefix(self) -> &'static str {
        match self {
            Self::Android => "android-v",
            Self::Windows => "windows-v",
        }
    }

    fn has_installer(self, name: &str) -> bool {
        let Some((_, extension)) = name.rsplit_once('.') else {
            return false;
        };
        match self {
            Self::Android => extension.eq_ignore_ascii_case("apk"),
            Self::Windows => {
                extension.eq_ignore_ascii_case("exe") || extension.eq_ignore_ascii_case("zip")
            }
        }
    }
}

#[derive(Debug)]
pub struct Update {
    pub version: Version,
    pub url: String,
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    state: String,
}

pub fn check(platform: Platform, current: &str) -> Result<Option<Update>, Box<dyn Error>> {
    let current = Version::parse(current)?;
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(8)))
        .max_redirects(0)
        .build()
        .into();
    let mut latest = None;
    for page in 1..=MAX_RELEASE_PAGES {
        let url = format!(
            "https://api.github.com/repos/{REPOSITORY}/releases?per_page={PAGE_SIZE}&page={page}"
        );
        let response = agent
            .get(&url)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "EZShare")
            .call()?;
        let more = response
            .headers()
            .get("link")
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.split(',').any(|part| part.contains("rel=\"next\"")));
        let data = response
            .into_body()
            .into_with_config()
            .limit(MAX_RESPONSE_BYTES)
            .read_to_vec()?;
        let releases = serde_json::from_slice(&data)?;
        if let Some(candidate) = select_update(releases, platform, &current)
            && latest
                .as_ref()
                .is_none_or(|update: &Update| update.version < candidate.version)
        {
            latest = Some(candidate);
        }
        if !more {
            return Ok(latest);
        }
    }
    Err(std::io::Error::other("GitHub returned too many release pages").into())
}

fn select_update(releases: Vec<Release>, platform: Platform, current: &Version) -> Option<Update> {
    releases
        .into_iter()
        .filter_map(|release| {
            if release.draft
                || release.prerelease
                || !release
                    .assets
                    .iter()
                    .any(|asset| asset.state == "uploaded" && platform.has_installer(&asset.name))
            {
                return None;
            }
            let version =
                Version::parse(release.tag_name.strip_prefix(platform.tag_prefix())?).ok()?;
            if !version.pre.is_empty() || !version.build.is_empty() || &version <= current {
                return None;
            }
            Some(Update {
                version,
                url: format!(
                    "https://github.com/{REPOSITORY}/releases/tag/{}",
                    release.tag_name
                ),
            })
        })
        .max_by(|a, b| a.version.cmp(&b.version))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picks_highest_newer_stable_release_with_an_installer_for_this_platform() {
        let releases = r#"[
            {"tag_name":"android-v1.5.0","draft":false,"prerelease":false,"assets":[{"name":"app.apk","state":"uploaded"}]},
            {"tag_name":"windows-v1.12.0","draft":false,"prerelease":false,"assets":[{"name":"tray.exe","state":"uploaded"}]},
            {"tag_name":"android-v1.10.0","draft":false,"prerelease":false,"assets":[{"name":"app.apk","state":"uploaded"}]},
            {"tag_name":"android-v1.99.0","draft":true,"prerelease":false,"assets":[{"name":"app.apk","state":"uploaded"}]},
            {"tag_name":"android-v2.0.0","draft":false,"prerelease":true,"assets":[{"name":"app.apk","state":"uploaded"}]},
            {"tag_name":"android-v2.1.0-beta.1","draft":false,"prerelease":false,"assets":[{"name":"app.apk","state":"uploaded"}]},
            {"tag_name":"android-v3.0.0","draft":false,"prerelease":false,"assets":[{"name":"app.apk","state":"new"}]},
            {"tag_name":"android-v4.0.0","draft":false,"prerelease":false,"assets":[{"name":"app.exe","state":"uploaded"}]}
        ]"#;
        let check = |platform, version| {
            select_update(
                serde_json::from_str(releases).unwrap(),
                platform,
                &Version::parse(version).unwrap(),
            )
        };
        let android = check(Platform::Android, "1.2.0").unwrap();
        assert_eq!(android.version.to_string(), "1.10.0");
        assert!(android.url.ends_with("/releases/tag/android-v1.10.0"));
        assert_eq!(
            check(Platform::Windows, "1.2.0")
                .unwrap()
                .version
                .to_string(),
            "1.12.0"
        );
        assert!(check(Platform::Android, "1.10.0").is_none());
        assert!(check(Platform::Windows, "2.0.0").is_none());
    }
}
