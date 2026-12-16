service_account <- "developer@example-project-1234.iam.gserviceaccount.com"

# Writes an ADC file of `type` and points GOOGLE_APPLICATION_CREDENTIALS at it
# for the calling test only.
# The call that installs the gargle fork, as gcs_token() prints it.
install_call <- 'renv::install("anthonyokc/gargle@impersonated-adc")'

local_adc_file <- function(
  type,
  account = service_account,
  env = parent.frame()
) {
  path <- withr::local_tempfile(fileext = ".json", .local_envir = env)
  lines <- if (identical(type, "impersonated_service_account")) {
    c(
      "{",
      '  "delegates": [],',
      paste0(
        '  "service_account_impersonation_url": ',
        '"https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/',
        account,
        ':generateAccessToken",'
      ),
      '  "source_credentials": {',
      '    "type": "authorized_user"',
      "  },",
      '  "type": "impersonated_service_account"',
      "}"
    )
  } else {
    c("{", paste0('  "type": "', type, '"'), "}")
  }
  writeLines(lines, path)
  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = path, .local_envir = env)
  path
}

# The message of `condition` with cli's line wrapping removed, so a long
# command matches as one line.
flat_message <- function(condition) {
  conditionMessage(condition) |>
    gsub(pattern = "\\s+", replacement = " ")
}

# Sets the impersonation variable for the calling test only.
local_impersonation <- function(value, env = parent.frame()) {
  withr::local_envvar(
    CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT = value,
    .local_envir = env
  )
}

# Replaces gargle's ADC and GCE credential functions for the calling test,
# records the scopes each one receives in `seen` and the number of ADC fetches
# in `seen$fetches`, and empties the token cache before and after the test.
local_gargle <- function(
  seen,
  app_default = "adc token",
  gce = NULL,
  env = parent.frame()
) {
  seen$fetches <- 0
  rm(list = ls(gcs_token_cache), envir = gcs_token_cache)
  withr::defer(
    rm(list = ls(gcs_token_cache), envir = gcs_token_cache),
    envir = env
  )
  local_mocked_bindings(
    credentials_app_default = function(scopes = NULL, ...) {
      seen$app_default <- scopes
      seen$fetches <- seen$fetches + 1
      app_default
    },
    credentials_gce = function(scopes = NULL, ...) {
      seen$gce <- scopes
      gce
    },
    .package = "gargle",
    .env = env
  )
}

test_that("adc_impersonated_account() reads the account from an impersonated ADC file", {
  local_adc_file("impersonated_service_account")
  expect_identical(adc_impersonated_account(), service_account)
})

test_that("adc_impersonated_account() returns NA for a user ADC file or no file", {
  local_adc_file("authorized_user")
  expect_identical(adc_impersonated_account(), NA_character_)

  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = tempfile())
  expect_identical(adc_impersonated_account(), NA_character_)
})

test_that("gcs_token() returns the ADC token with the cloud-platform scope", {
  local_adc_file("impersonated_service_account")
  local_impersonation(service_account)
  seen <- new.env()
  local_gargle(seen)

  expect_no_warning(token <- gcs_token())
  expect_identical(token, "adc token")
  expect_identical(
    seen$app_default,
    "https://www.googleapis.com/auth/cloud-platform"
  )
  expect_null(seen$gce)
})

test_that("gcs_token() accepts a user ADC file without a warning when no service account is named", {
  local_adc_file("authorized_user")
  local_impersonation(NA)
  local_gargle(new.env())

  expect_no_warning(token <- gcs_token())
  expect_identical(token, "adc token")
})

test_that("gcs_token() warns when the repository names a service account but ADC holds your login", {
  withr::local_options(rlib_warning_verbosity = "verbose")
  local_adc_file("authorized_user")
  local_impersonation(service_account)
  local_gargle(new.env())

  login_warning <- expect_warning(token <- gcs_token(), "R uses your own login")
  warning_text <- flat_message(login_warning)
  fix_command <- paste0(
    "`gcloud auth application-default login --impersonate-service-account=",
    service_account,
    "`"
  )

  expect_match(
    warning_text,
    "the ADC file holds a plain user login",
    fixed = TRUE
  )
  expect_match(warning_text, "`gcloud auth login --update-adc`", fixed = TRUE)
  expect_match(
    warning_text,
    "without `--impersonate-service-account`",
    fixed = TRUE
  )
  expect_match(warning_text, fix_command, fixed = TRUE)
  expect_identical(token, "adc token")
})

test_that("gcs_token() warns when the ADC file and the variable name different accounts", {
  withr::local_options(rlib_warning_verbosity = "verbose")
  local_adc_file("impersonated_service_account")
  local_impersonation("other@example-project-1234.iam.gserviceaccount.com")
  local_gargle(new.env())

  expect_warning(token <- gcs_token(), "R uses the account in the ADC file")
  expect_identical(token, "adc token")
})

test_that("gcs_token() names the gargle it needs when gargle cannot read an impersonated ADC file", {
  local_adc_file("impersonated_service_account")
  local_impersonation(NA)
  local_gargle(new.env(), app_default = NULL)

  withr::local_options(cli.width = 1000)
  error_text <- gcs_token() |>
    expect_error() |>
    conditionMessage()

  expect_match(error_text, "cannot read it", fixed = TRUE)
  expect_match(error_text, "opi Nix shell", fixed = TRUE)
  expect_match(error_text, install_call, fixed = TRUE)
})

test_that("impersonated_adc_hint() names a gargle older than the fork", {
  old_hint <- impersonated_adc_hint("1.7.0")
  fork_hint <- impersonated_adc_hint("1.7.0.9000")

  expect_match(old_hint[[1]], "gargle 1.7.0 cannot read it", fixed = TRUE)
  expect_match(fork_hint[[1]], "this gargle cannot read it", fixed = TRUE)
  expect_match(fork_hint[[4]], install_call, fixed = TRUE)
  expect_match(fork_hint[[4]], "tree/impersonated-adc", fixed = TRUE)
})

test_that("gcs_token() says when R read the default gcloud folder", {
  withr::local_options(cli.width = 1000)
  local_impersonation(NA)
  seen <- new.env()
  local_gargle(seen, app_default = NULL)
  # The test never reads the developer's own ADC file.
  absent_adc_path <- tempfile()
  local_mocked_bindings(adc_file_path = function() absent_adc_path)
  folder_text <- "R read the default gcloud folder"

  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = NA, CLOUDSDK_CONFIG = NA)
  default_text <- gcs_token() |>
    expect_error() |>
    conditionMessage()
  project_config <- tempfile()
  withr::local_envvar(CLOUDSDK_CONFIG = project_config)
  project_text <- gcs_token() |>
    expect_error() |>
    conditionMessage()

  expect_match(default_text, folder_text, fixed = TRUE)
  expect_no_match(project_text, folder_text, fixed = TRUE)
})

test_that("gcs_token() uses the attached service account when there is no ADC file", {
  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = tempfile())
  local_impersonation(NA)
  seen <- new.env()
  local_gargle(seen, gce = "gce token")

  expect_identical(gcs_token(), "gce token")
  expect_null(seen$app_default)
})

test_that("gcs_token() stops with the plain sign-in command when no service account is named", {
  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = tempfile())
  local_impersonation(NA)
  local_gargle(new.env())

  token_error <- gcs_token() |>
    rlang::catch_cnd(classes = "error")
  error_text <- flat_message(token_error)

  expect_match(
    error_text,
    "Run `gcloud auth application-default login` in the repository.",
    fixed = TRUE
  )
  expect_match(
    error_text,
    "add `--impersonate-service-account=<sa>`",
    fixed = TRUE
  )
  expect_match(
    error_text,
    "`gcloud auth login --update-adc` does not act as the service account",
    fixed = TRUE
  )
})

test_that("gcs_token() stops with the full impersonation command when a service account is named", {
  absent_adc_path <- tempfile()
  withr::local_envvar(GOOGLE_APPLICATION_CREDENTIALS = absent_adc_path)
  local_impersonation(service_account)
  seen <- new.env()
  local_gargle(seen)
  login_step <- paste0(
    "Run `gcloud auth application-default login --impersonate-service-account=",
    service_account,
    "` in the repository."
  )

  token_error <- gcs_token() |>
    rlang::catch_cnd(classes = "error")
  error_text <- flat_message(token_error)
  login_position <- regexpr(login_step, error_text, fixed = TRUE)
  note_position <- regexpr("--update-adc", error_text, fixed = TRUE)

  expect_match(error_text, login_step, fixed = TRUE)
  expect_no_match(error_text, "<sa>", fixed = TRUE)
  # The full command is the first instruction, before the --update-adc note.
  expect_lt(login_position, note_position)
})

test_that("gcs_token() reuses its token until 5 minutes before expiry or until the ADC file changes", {
  adc_path <- local_adc_file("authorized_user")
  local_impersonation(NA)
  seen <- new.env()
  local_gargle(seen)
  start_time <- as.POSIXct("2026-12-02 12:00:00", tz = "UTC")
  clock <- new.env()
  clock$now <- start_time
  local_mocked_bindings(gcs_now = function() clock$now)

  gcs_token()
  clock$now <- start_time + 3600 - 301
  gcs_token()
  fetches_before_refresh <- seen$fetches
  clock$now <- start_time + 3600 - 299
  gcs_token()
  fetches_at_refresh <- seen$fetches
  cat("\n", file = adc_path, append = TRUE)
  gcs_token()

  expect_equal(fetches_before_refresh, 1)
  expect_equal(fetches_at_refresh, 2)
  expect_equal(seen$fetches, 3)
})

test_that("adc_file_path() finds the gcloud folder under APPDATA on Windows", {
  withr::local_envvar(
    GOOGLE_APPLICATION_CREDENTIALS = NA,
    CLOUDSDK_CONFIG = NA,
    APPDATA = "C:/Users/me/AppData/Roaming"
  )
  expected_path <- "C:/Users/me/AppData/Roaming/gcloud/application_default_credentials.json"

  adc_file_path(os_type = "windows") |>
    expect_equal(expected_path)
})
