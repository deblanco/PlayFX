//! Which edition this build is: the free GitHub one (a notarized DMG that updates itself) or the paid Mac App
//! Store one (sandboxed, updated by the App Store, no Steady Wi-Fi). Picked at build time by the Cargo feature
//! (`github`, the default, or `appstore`); the UI reads it from `app_info`.

/// An edition of PlayFX.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edition {
    GitHub,
    AppStore,
}

/// This build's edition.
pub const EDITION: Edition = if cfg!(feature = "appstore") { Edition::AppStore } else { Edition::GitHub };

impl Edition {
    /// As `app_info` names it to the UI: "github" or "appStore".
    pub fn name(self) -> &'static str {
        match self {
            Edition::GitHub => "github",
            Edition::AppStore => "appStore",
        }
    }

    /// The build's commit as reports, the log and Diagnostics show it: "e038cd8", or "e038cd8, App Store". (The
    /// reports Worker keeps `commit` and drops fields it doesn't know, so the edition rides along in it.)
    pub fn commit_label(self, commit: &str) -> String {
        match self {
            Edition::GitHub => commit.to_string(),
            Edition::AppStore => format!("{commit}, App Store"),
        }
    }

    /// The players' help page: docs/HELP.md on GitHub, or the site's support page for the store edition: a store
    /// app's own link mustn't open a page with the GitHub downloads (HELP.md's update and More help sections). The
    /// support page is the store listing's Support URL; HELP.md, which it links to for detail, names no price.
    pub fn help_url(self) -> &'static str {
        match self {
            Edition::GitHub => "https://github.com/deblanco/PlayFX/blob/main/docs/HELP.md",
            Edition::AppStore => "https://deblanco.github.io/PlayFX/support/",
        }
    }

    pub fn is_app_store(self) -> bool {
        self == Edition::AppStore
    }
}
