use std::process::Output;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use serde::Deserialize;
use tokio::process::Command;
use tokio::sync::{Mutex, OnceCell};

use crate::error::{AppError, AppResult};
use crate::process_env::ProcessEnv;

const ANT: &str = "ant";
const SAVED_KEY_SOURCE: &str = "your saved API key";
const OAUTH_BETA: &str = "oauth-2025-04-20";
const TOKEN_TTL: Duration = Duration::from_secs(60);
const ANT_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, PartialEq, Eq)]
pub enum Credential {
    ApiKey(String),
    OAuth(String),
}

impl Credential {
    pub fn header(&self) -> (&'static str, String) {
        match self {
            Self::ApiKey(key) => ("x-api-key", key.clone()),
            Self::OAuth(token) => ("authorization", format!("Bearer {token}")),
        }
    }

    pub fn beta(&self) -> Option<&'static str> {
        matches!(self, Self::OAuth(_)).then_some(OAUTH_BETA)
    }
}

#[async_trait]
pub trait CredentialProvider: Send + Sync {
    async fn credential(&self) -> AppResult<Credential>;

    /// Reports that the API turned `credential` down for `reason`. It is not handed out again
    /// from a cache, and the error says how to replace it.
    async fn rejected(&self, credential: &Credential, reason: &str) -> AppError;
}

fn rejection(source: &str, remedy: &str, reason: &str) -> AppError {
    AppError::Auth(format!("{source} was rejected ({reason}); {remedy}"))
}

/// A provider whose origin the UI can name.
#[async_trait]
pub trait CredentialSource: CredentialProvider {
    fn describe(&self) -> String;

    /// The names of the profiles the user can choose between; none when there is no choice.
    async fn profiles(&self) -> Vec<String> {
        Vec::new()
    }
}

pub struct StaticApiKey(String);

#[async_trait]
impl CredentialProvider for StaticApiKey {
    async fn credential(&self) -> AppResult<Credential> {
        Ok(Credential::ApiKey(self.0.clone()))
    }

    async fn rejected(&self, _: &Credential, reason: &str) -> AppError {
        rejection(&self.describe(), "replace it in your shell, or save a key in Settings (⌘,)", reason)
    }
}

#[async_trait]
impl CredentialSource for StaticApiKey {
    fn describe(&self) -> String {
        "ANTHROPIC_API_KEY".into()
    }
}

/// What the user saved in the app, a key or the name of a profile. Blank text counts as nothing.
#[derive(Default)]
pub struct SavedSetting(RwLock<Option<String>>);

impl SavedSetting {
    fn set(&self, text: Option<String>) {
        let text = text.map(|t| t.trim().to_string()).filter(|t| !t.is_empty());
        *self.0.write().expect("saved setting lock") = text;
    }

    fn get(&self) -> Option<String> {
        self.0.read().expect("saved setting lock").clone()
    }
}

/// One entry of `ant profile list`.
#[derive(Deserialize)]
struct ListedProfile {
    name: String,
}

struct Minted {
    token: String,
    profile: Option<String>,
    at: Instant,
}

/// Short-lived OAuth token minted by `ant auth print-credentials`, which refreshes as needed.
/// The profile chosen in the app is shared with whoever saves it, so a change reaches a
/// provider that is already in use.
pub struct AntProfile {
    env: ProcessEnv,
    chosen: Arc<SavedSetting>,
    cached: Mutex<Option<Minted>>,
}

impl AntProfile {
    pub fn new(env: ProcessEnv, chosen: Arc<SavedSetting>) -> Self {
        Self {
            env,
            chosen,
            cached: Mutex::new(None),
        }
    }

    /// The profile chosen in the app, else the one the shell names. With neither, `ant` is
    /// left to use its own active profile.
    fn profile(&self) -> Option<String> {
        self.chosen.get().or_else(|| self.env.var("ANTHROPIC_PROFILE").map(str::to_string))
    }

    async fn mint(&self, profile: Option<&str>) -> AppResult<String> {
        let mut command = self.env.command(ANT);
        if let Some(profile) = profile {
            command.args(["--profile", profile]);
        }
        let output = answer(command.args(["auth", "print-credentials", "--access-token"])).await?;
        let token = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if output.status.success() && !token.is_empty() {
            Ok(token)
        } else {
            Err(AppError::Auth(format!(
                "{} has no usable token ({}); {}",
                describe_profile(profile),
                String::from_utf8_lossy(&output.stderr).trim(),
                login_advice(profile)
            )))
        }
    }
}

async fn answer(command: &mut Command) -> AppResult<Output> {
    tokio::time::timeout(ANT_TIMEOUT, command.output())
        .await
        .map_err(|_| AppError::Auth(format!("`ant` did not respond within {}s", ANT_TIMEOUT.as_secs())))?
        .map_err(|e| AppError::Auth(format!("cannot run `ant`: {e}")))
}

fn describe_profile(profile: Option<&str>) -> String {
    match profile {
        Some(name) => format!("ant profile '{name}'"),
        None => "the active ant profile".into(),
    }
}

/// The command has a line to itself, unquoted, so that copying it picks up nothing else: `ant`
/// takes a stray quote as part of the profile's name.
fn login_advice(profile: Option<&str>) -> String {
    let option = profile.map(|name| format!(" --profile {name}")).unwrap_or_default();
    format!("log in again with:\nant auth login{option}")
}

#[async_trait]
impl CredentialProvider for AntProfile {
    async fn credential(&self) -> AppResult<Credential> {
        let mut cached = self.cached.lock().await;
        let profile = self.profile();
        if let Some(minted) = cached.as_ref() {
            if minted.profile == profile && minted.at.elapsed() < TOKEN_TTL {
                return Ok(Credential::OAuth(minted.token.clone()));
            }
        }
        let token = self.mint(profile.as_deref()).await?;
        *cached = Some(Minted {
            token: token.clone(),
            profile,
            at: Instant::now(),
        });
        Ok(Credential::OAuth(token))
    }

    /// `ant` hands out an expired token, and reports success, when it cannot refresh it. So the
    /// API is the first to notice that a login has run out.
    async fn rejected(&self, credential: &Credential, reason: &str) -> AppError {
        let is_rejected = |minted: &mut Minted| *credential == Credential::OAuth(minted.token.clone());
        let profile = match self.cached.lock().await.take_if(is_rejected) {
            Some(minted) => minted.profile,
            None => self.profile(),
        };
        let profile = profile.as_deref();
        rejection(&describe_profile(profile), &login_advice(profile), reason)
    }
}

#[async_trait]
impl CredentialSource for AntProfile {
    fn describe(&self) -> String {
        describe_profile(self.profile().as_deref())
    }

    /// `ant` prints one JSON object after another. An `ant` that cannot list its profiles
    /// offers none.
    async fn profiles(&self) -> Vec<String> {
        let mut command = self.env.command(ANT);
        let listing = answer(command.args(["--format", "json", "profile", "list"])).await;
        let output = listing.map(|output| output.stdout).unwrap_or_default();
        serde_json::Deserializer::from_slice(&output)
            .into_iter::<ListedProfile>()
            .map_while(Result::ok)
            .map(|profile| profile.name)
            .collect()
    }
}

/// What the user's shell offers: an exported key, else an `ant` profile when `ant` is installed.
pub fn resolve_provider(env: &ProcessEnv, chosen: Arc<SavedSetting>) -> Option<Box<dyn CredentialSource>> {
    if let Some(key) = env.var("ANTHROPIC_API_KEY") {
        return Some(Box::new(StaticApiKey(key.to_string())));
    }
    env.resolve(ANT)?;
    Some(Box::new(AntProfile::new(env.clone(), chosen)))
}

/// Where the user's shell environment is read from.
#[async_trait]
pub trait ShellEnvironment: Send + Sync {
    async fn load(&self) -> ProcessEnv;
}

/// The user's login shell, whose profile a Finder-launched app does not inherit.
pub struct LoginShell;

#[async_trait]
impl ShellEnvironment for LoginShell {
    async fn load(&self) -> ProcessEnv {
        ProcessEnv::load().await
    }
}

#[async_trait]
impl ShellEnvironment for ProcessEnv {
    async fn load(&self) -> ProcessEnv {
        self.clone()
    }
}

/// The key saved in the app wins; the shell is only consulted, once, when there is none.
pub struct CredentialChain {
    saved_key: SavedSetting,
    ant_profile: Arc<SavedSetting>,
    environment: Box<dyn ShellEnvironment>,
    shell: OnceCell<Option<Box<dyn CredentialSource>>>,
}

impl Default for CredentialChain {
    fn default() -> Self {
        Self::new(Box::new(LoginShell))
    }
}

impl CredentialChain {
    pub fn new(environment: Box<dyn ShellEnvironment>) -> Self {
        Self {
            saved_key: SavedSetting::default(),
            ant_profile: Arc::default(),
            environment,
            shell: OnceCell::new(),
        }
    }

    pub fn save_key(&self, key: Option<String>) {
        self.saved_key.set(key);
    }

    /// The `ant` profile to use when the shell offers `ant`; `None` leaves the choice to the
    /// shell, and then to `ant`.
    pub fn save_profile(&self, name: Option<String>) {
        self.ant_profile.set(name);
    }

    /// Names where the credential comes from, or `None` when the user has yet to provide one.
    pub async fn source(&self) -> Option<String> {
        if self.saved_key.get().is_some() {
            return Some(SAVED_KEY_SOURCE.into());
        }
        self.shell().await.map(CredentialSource::describe)
    }

    /// The `ant` profiles the user can choose between.
    pub async fn profiles(&self) -> Vec<String> {
        match self.shell().await {
            Some(source) => source.profiles().await,
            None => Vec::new(),
        }
    }

    async fn shell(&self) -> Option<&dyn CredentialSource> {
        let resolve = || async { resolve_provider(&self.environment.load().await, Arc::clone(&self.ant_profile)) };
        self.shell.get_or_init(resolve).await.as_deref()
    }
}

#[async_trait]
impl CredentialProvider for CredentialChain {
    async fn credential(&self) -> AppResult<Credential> {
        if let Some(key) = self.saved_key.get() {
            return Ok(Credential::ApiKey(key));
        }
        match self.shell().await {
            Some(provider) => provider.credential().await,
            None => Err(no_credential()),
        }
    }

    async fn rejected(&self, credential: &Credential, reason: &str) -> AppError {
        if self.saved_key.get().is_some() {
            return rejection(SAVED_KEY_SOURCE, "replace it in Settings (⌘,)", reason);
        }
        match self.shell().await {
            Some(provider) => provider.rejected(credential, reason).await,
            None => no_credential(),
        }
    }
}

fn no_credential() -> AppError {
    AppError::Auth("no Anthropic API key; add one in Settings (⌘,)".into())
}

#[async_trait]
impl<T: CredentialProvider + ?Sized> CredentialProvider for Arc<T> {
    async fn credential(&self) -> AppResult<Credential> {
        (**self).credential().await
    }

    async fn rejected(&self, credential: &Credential, reason: &str) -> AppError {
        (**self).rejected(credential, reason).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn oauth_uses_bearer_and_beta() {
        let cred = Credential::OAuth("t".into());
        assert_eq!(cred.header(), ("authorization", "Bearer t".to_string()));
        assert_eq!(cred.beta(), Some(OAUTH_BETA));
    }

    fn path_with_scripted_ant(script: &str) -> tempfile::TempDir {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let ant = dir.path().join(ANT);
        std::fs::write(&ant, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&ant, std::fs::Permissions::from_mode(0o755)).unwrap();
        dir
    }

    /// A stand-in for `ant` that answers with its own arguments and counts how often it ran.
    fn path_with_ant() -> tempfile::TempDir {
        path_with_scripted_ant("echo run >> \"$0.runs\"; echo \"$*\"")
    }

    fn runs(bin: &tempfile::TempDir) -> usize {
        let log = std::fs::read_to_string(bin.path().join("ant.runs")).unwrap_or_default();
        log.lines().count()
    }

    /// The shell of a user who has `ant`. An empty `profile` stands for no `ANTHROPIC_PROFILE`.
    fn shell_with(bin: &tempfile::TempDir, profile: &str) -> ProcessEnv {
        ProcessEnv::from_vars([("ANTHROPIC_PROFILE", profile), ("PATH", bin.path().to_str().unwrap())])
    }

    fn chosen(name: Option<&str>) -> Arc<SavedSetting> {
        let choice = Arc::new(SavedSetting::default());
        choice.set(name.map(String::from));
        choice
    }

    fn token(arguments: &str) -> Credential {
        Credential::OAuth(arguments.into())
    }

    #[test]
    fn provider_prefers_the_api_key_and_then_ant() {
        let bin = path_with_ant();
        let path = bin.path().to_str().unwrap();
        let describe = |env: ProcessEnv| resolve_provider(&env, chosen(Some("mine"))).unwrap().describe();
        assert_eq!(
            describe(ProcessEnv::from_vars([("ANTHROPIC_API_KEY", "k"), ("PATH", path)])),
            "ANTHROPIC_API_KEY"
        );
        assert_eq!(
            describe(ProcessEnv::from_vars([("ANTHROPIC_API_KEY", ""), ("PATH", path)])),
            "ant profile 'mine'"
        );
    }

    #[test]
    fn a_shell_without_a_key_or_ant_offers_nothing() {
        let empty = tempfile::tempdir().unwrap();
        let env = ProcessEnv::from_vars([("ANTHROPIC_PROFILE", "p"), ("PATH", empty.path().to_str().unwrap())]);
        assert!(resolve_provider(&env, chosen(Some("mine"))).is_none());
    }

    #[tokio::test]
    async fn the_profile_chosen_in_the_app_wins_over_the_one_the_shell_names() {
        let bin = path_with_ant();
        let ant = AntProfile::new(shell_with(&bin, "shell"), chosen(Some("mine")));

        assert_eq!(ant.describe(), "ant profile 'mine'");
        assert!(ant.credential().await.unwrap() == token("--profile mine auth print-credentials --access-token"));
    }

    #[tokio::test]
    async fn without_a_chosen_profile_the_one_the_shell_names_is_used() {
        let bin = path_with_ant();
        let ant = AntProfile::new(shell_with(&bin, "shell"), chosen(None));

        assert_eq!(ant.describe(), "ant profile 'shell'");
        assert!(ant.credential().await.unwrap() == token("--profile shell auth print-credentials --access-token"));
    }

    #[tokio::test]
    async fn without_any_profile_ant_is_left_to_use_its_active_one() {
        let bin = path_with_ant();
        let ant = AntProfile::new(shell_with(&bin, ""), chosen(None));

        assert_eq!(ant.describe(), "the active ant profile");
        assert!(ant.credential().await.unwrap() == token("auth print-credentials --access-token"));
    }

    #[tokio::test]
    async fn a_token_is_reused_until_the_profile_changes() {
        let bin = path_with_ant();
        let choice = chosen(Some("first"));
        let ant = AntProfile::new(shell_with(&bin, ""), Arc::clone(&choice));

        ant.credential().await.unwrap();
        ant.credential().await.unwrap();
        assert_eq!(runs(&bin), 1);

        choice.set(Some("second".into()));
        assert_eq!(ant.describe(), "ant profile 'second'");
        assert!(ant.credential().await.unwrap() == token("--profile second auth print-credentials --access-token"));
        assert_eq!(runs(&bin), 2);
    }

    #[tokio::test]
    async fn a_profile_without_a_token_names_the_login_command() {
        let bin = path_with_scripted_ant("echo 'not logged in' >&2; exit 1");
        let env = shell_with(&bin, "");

        let named = AntProfile::new(env.clone(), chosen(Some("mine"))).credential().await.err().unwrap();
        let active = AntProfile::new(env, chosen(None)).credential().await.err().unwrap();

        assert_eq!(
            named.to_string(),
            "authentication failed: ant profile 'mine' has no usable token (not logged in); log in again with:\nant auth login --profile mine"
        );
        assert_eq!(
            active.to_string(),
            "authentication failed: the active ant profile has no usable token (not logged in); log in again with:\nant auth login"
        );
    }

    #[tokio::test]
    async fn the_profiles_to_choose_from_are_the_ones_ant_lists() {
        let bin = path_with_scripted_ant(
            r#"[ "$*" = "--format json profile list" ] || exit 1
echo '{ "name": "default", "active": false }'
echo '{ "name": "work", "active": true }'"#,
        );
        let chain = CredentialChain::new(Box::new(shell_with(&bin, "")));

        assert_eq!(chain.profiles().await, ["default", "work"]);
    }

    #[tokio::test]
    async fn a_shell_without_ant_offers_no_profiles() {
        let empty = tempfile::tempdir().unwrap();
        let chain = CredentialChain::new(Box::new(shell_with(&empty, "")));

        assert!(chain.profiles().await.is_empty());
        assert_eq!(chain.source().await, None);
    }

    #[tokio::test]
    async fn an_ant_that_cannot_list_its_profiles_offers_none() {
        let bin = path_with_scripted_ant("echo 'No help topic for profile'; exit 3");
        let chain = CredentialChain::new(Box::new(shell_with(&bin, "")));

        assert!(chain.profiles().await.is_empty());
    }

    #[tokio::test]
    async fn a_rejected_token_is_minted_again_and_the_error_names_the_login_command() {
        let bin = path_with_ant();
        let ant = AntProfile::new(shell_with(&bin, ""), chosen(Some("mine")));
        let stale = ant.credential().await.unwrap();

        let error = ant.rejected(&stale, "HTTP 401: expired").await;

        assert_eq!(
            error.to_string(),
            "authentication failed: ant profile 'mine' was rejected (HTTP 401: expired); log in again with:\nant auth login --profile mine"
        );
        ant.credential().await.unwrap();
        assert_eq!(runs(&bin), 2);
    }

    #[tokio::test]
    async fn a_late_rejection_of_an_older_token_keeps_the_newer_one() {
        let bin = path_with_ant();
        let ant = AntProfile::new(shell_with(&bin, ""), chosen(Some("mine")));
        ant.credential().await.unwrap();

        ant.rejected(&token("older"), "HTTP 401: expired").await;

        ant.credential().await.unwrap();
        assert_eq!(runs(&bin), 1);
    }

    #[tokio::test]
    async fn a_rejected_key_is_traced_to_where_it_came_from() {
        let shell = ProcessEnv::from_vars([("ANTHROPIC_API_KEY", "from-shell")]);
        let chain = CredentialChain::new(Box::new(shell));
        let from_shell = chain.credential().await.unwrap();
        let error = chain.rejected(&from_shell, "HTTP 401: invalid").await.to_string();
        assert!(error.contains("ANTHROPIC_API_KEY was rejected"), "{error}");

        chain.save_key(Some("saved".into()));
        let saved = chain.credential().await.unwrap();
        assert_eq!(
            chain.rejected(&saved, "HTTP 401: invalid").await.to_string(),
            "authentication failed: your saved API key was rejected (HTTP 401: invalid); replace it in Settings (⌘,)"
        );
    }

    #[tokio::test]
    async fn a_profile_saved_after_the_shell_was_read_is_used_at_once() {
        let bin = path_with_ant();
        let chain = CredentialChain::new(Box::new(shell_with(&bin, "")));
        assert_eq!(chain.source().await.as_deref(), Some("the active ant profile"));

        chain.save_profile(Some("  mine\n".into()));
        assert_eq!(chain.source().await.as_deref(), Some("ant profile 'mine'"));
        assert!(chain.credential().await.unwrap() == token("--profile mine auth print-credentials --access-token"));

        chain.save_profile(Some("  ".into()));
        assert_eq!(chain.source().await.as_deref(), Some("the active ant profile"));
    }

    /// Fails the test if the chain reads the shell at all.
    struct UnreadShell;

    #[async_trait]
    impl ShellEnvironment for UnreadShell {
        async fn load(&self) -> ProcessEnv {
            panic!("the shell was consulted")
        }
    }

    #[tokio::test]
    async fn the_saved_key_wins_over_the_shell() {
        let shell = ProcessEnv::from_vars([("ANTHROPIC_API_KEY", "from-shell")]);
        let chain = CredentialChain::new(Box::new(shell));
        assert_eq!(chain.source().await.as_deref(), Some("ANTHROPIC_API_KEY"));
        assert!(chain.credential().await.unwrap() == Credential::ApiKey("from-shell".into()));

        chain.save_key(Some("  saved\n".into()));
        assert_eq!(chain.source().await.as_deref(), Some(SAVED_KEY_SOURCE));
        assert!(chain.credential().await.unwrap() == Credential::ApiKey("saved".into()));

        chain.save_key(Some("  ".into()));
        assert_eq!(chain.source().await.as_deref(), Some("ANTHROPIC_API_KEY"));
    }

    #[tokio::test]
    async fn a_saved_key_never_consults_the_shell() {
        let chain = CredentialChain::new(Box::new(UnreadShell));
        chain.save_key(Some("saved".into()));

        assert!(chain.credential().await.unwrap() == Credential::ApiKey("saved".into()));
        assert_eq!(chain.source().await.as_deref(), Some(SAVED_KEY_SOURCE));
    }

    #[tokio::test]
    async fn without_any_credential_the_error_points_at_settings() {
        let chain = CredentialChain::new(Box::new(ProcessEnv::default()));
        assert_eq!(chain.source().await, None);
        let err = chain.credential().await.err().unwrap();
        assert_eq!(
            err.to_string(),
            "authentication failed: no Anthropic API key; add one in Settings (⌘,)"
        );
    }

    #[test]
    fn api_key_uses_x_api_key_without_beta() {
        let cred = Credential::ApiKey("k".into());
        assert_eq!(cred.header(), ("x-api-key", "k".to_string()));
        assert_eq!(cred.beta(), None);
    }
}
