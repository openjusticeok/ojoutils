# Application Default Credentials ==============================================
#
# The GCS helpers authenticate with the repository's Application Default
# Credentials (ADC) file. `gcloud auth application-default login
# --impersonate-service-account=<sa>` makes that file act as the repository's
# service account. Only a gargle that includes
# https://github.com/r-lib/gargle/pull/311 reads such a file; the opi Nix shell
# installs one, and `renv::install("anthonyokc/gargle@impersonated-adc")`
# installs the same fork elsewhere.

cloud_platform_scope <- "https://www.googleapis.com/auth/cloud-platform"
impersonation_env_var <- "CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT"

# The ADC file that gargle, google-auth, and the OpenTofu provider read:
# `GOOGLE_APPLICATION_CREDENTIALS`, or the file in the gcloud folder. The
# gcloud folder is `CLOUDSDK_CONFIG` when set, `%APPDATA%\gcloud` on Windows,
# and `~/.config/gcloud` elsewhere, as gargle's unexported
# credentials_app_default_path() finds it.
adc_file_path <- function(os_type = .Platform$OS.type) {
  path <- Sys.getenv("GOOGLE_APPLICATION_CREDENTIALS")
  if (nzchar(path)) {
    return(path)
  }

  config <- Sys.getenv("CLOUDSDK_CONFIG")
  if (!nzchar(config)) {
    config <- if (identical(os_type, "windows")) {
      Sys.getenv("APPDATA", Sys.getenv("SystemDrive", "C:")) |>
        file.path("gcloud")
    } else {
      "~/.config/gcloud"
    }
  }

  file.path(config, "application_default_credentials.json")
}

# The service account that an impersonated ADC file names. Returns `NA` when the
# file is missing or holds another type, and `""` when the file is impersonated
# but names no account that the pattern finds. gcloud writes the file with fixed
# keys, so a pattern match finds the top-level type without a JSON parser.
adc_impersonated_account <- function(path = adc_file_path()) {
  if (!file.exists(path)) {
    return(NA_character_)
  }
  text <- paste(readLines(path, warn = FALSE), collapse = "\n")
  impersonated <- '"type"\\s*:\\s*"impersonated_service_account"'
  if (!grepl(impersonated, text)) {
    return(NA_character_)
  }
  match <- regmatches(
    text,
    regexec("serviceAccounts/([^:\"]+):generateAccessToken", text)
  )[[1]]
  if (length(match) < 2) "" else match[[2]]
}

# Warns when the repository names a service account in
# CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT but R does not run as it: either
# the ADC file holds your own login, or it impersonates another account. Each
# warning appears once per session.
warn_adc_identity <- function(account, adc_exists) {
  variable <- Sys.getenv(impersonation_env_var)
  if (!nzchar(variable) || !adc_exists) {
    return(invisible(NULL))
  }
  switch_hint <- paste0(
    "To act as the service account, run ",
    adc_impersonation_command(variable),
    "."
  )
  if (is.na(account)) {
    cli::cli_warn(
      c(
        "R uses your own login, with all of your access.",
        "i" = "{.envvar {impersonation_env_var}} names {.email {variable}}, but the ADC file holds a plain user login.",
        "i" = "{.code gcloud auth login --update-adc}, or {.code gcloud auth application-default login} without {.code --impersonate-service-account}, writes one.",
        "i" = switch_hint
      ),
      .frequency = "once",
      .frequency_id = paste0("ojoutils-adc-user-", variable)
    )
  } else if (nzchar(account) && !identical(account, variable)) {
    cli::cli_warn(
      c(
        "The ADC file impersonates {.email {account}}.",
        "i" = "{.envvar {impersonation_env_var}} names {.email {variable}}.",
        "i" = "R uses the account in the ADC file."
      ),
      .frequency = "once",
      .frequency_id = paste0("ojoutils-adc-mismatch-", account, "-", variable)
    )
  }
  invisible(NULL)
}

# The cli markup for the command that writes an ADC file impersonating
# `account`. The account goes into the text as is, so cli formats only the
# markup around it.
adc_impersonation_command <- function(account) {
  paste0(
    "{.code gcloud auth application-default login ",
    "--impersonate-service-account=",
    account,
    "}"
  )
}

# The sign-in steps that gcs_token() shows when it fetches no token. When
# CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT names a service account, the full
# command for that account comes first; otherwise the plain command and the
# flag to add.
adc_login_hint <- function() {
  variable <- Sys.getenv(impersonation_env_var)
  update_adc_note <- paste(
    "{.code gcloud auth login --update-adc} does not act as the service",
    "account."
  )

  if (nzchar(variable)) {
    impersonation_command <- adc_impersonation_command(variable)
    login_step <- paste("Run", impersonation_command, "in the repository.")

    return(c(
      "i" = login_step,
      "i" = update_adc_note
    ))
  }

  c(
    "i" = "Run {.code gcloud auth application-default login} in the repository.",
    "i" = "To use the repository's service account, add {.code --impersonate-service-account=<sa>}.",
    "i" = update_adc_note
  )
}

# The fork of gargle that carries r-lib/gargle#311, and its version. The opi
# Nix shell builds the same commit.
gargle_fork_branch <- "anthonyokc/gargle@impersonated-adc"
gargle_fork_url <- "https://github.com/anthonyokc/gargle/tree/impersonated-adc"
gargle_fork_version <- "1.7.0.9000"

# The steps that gcs_token() shows when gargle returns no token for an ADC
# file that impersonates a service account. Below the fork's version, the
# first line names the installed gargle.
impersonated_adc_hint <- function(
  gargle_version = getNamespaceVersion("gargle")
) {
  is_old_gargle <- package_version(gargle_version) < gargle_fork_version
  reader_text <- if (is_old_gargle) {
    paste("gargle", gargle_version)
  } else {
    "this gargle"
  }
  install_step <- paste0(
    "Or run {.code renv::install(\"",
    gargle_fork_branch,
    "\")} and restart R ({.url ",
    gargle_fork_url,
    "})."
  )

  c(
    "i" = paste0(
      "The file impersonates a service account, and ",
      reader_text,
      " cannot read it."
    ),
    "i" = "Use a gargle that includes {.url https://github.com/r-lib/gargle/pull/311}:",
    "*" = "Start R in the opi Nix shell, which installs one.",
    "*" = install_step
  )
}

# A hint for an R session that read the default gcloud folder. A project that
# sets CLOUDSDK_CONFIG in .env loads it through direnv, which runs only in the
# project folder.
default_gcloud_hint <- function() {
  credentials_path <- Sys.getenv("GOOGLE_APPLICATION_CREDENTIALS")
  config_path <- Sys.getenv("CLOUDSDK_CONFIG")

  if (nzchar(credentials_path) || nzchar(config_path)) {
    no_hint <- character()
    return(no_hint)
  }

  c(
    "i" = "R read the default gcloud folder. If the project's {.file .env} sets {.envvar CLOUDSDK_CONFIG}, start R from the project folder so direnv loads it."
  )
}
