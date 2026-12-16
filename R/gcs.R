#' Authenticate with Google Cloud Storage (deprecated)
#'
#' @description
#' `gcs_auth_bucket()` is deprecated. The ojoutils GCS helpers sign in on each
#' call with [gcs_token()], so they no longer need it. To sign in
#' googleCloudStorageR directly, call
#' `googleCloudStorageR::gcs_auth(token = gcs_token())` and
#' [googleCloudStorageR::gcs_global_bucket()].
#'
#' @details
#' The function still works, and it warns that it is deprecated. It fetches a
#' token with cloud-platform scope through [gcs_token()], authenticates
#' `googleCloudStorageR` with it, and sets the global bucket so that later
#' `googleCloudStorageR` operations don't need the bucket parameter. The token
#' belongs to the account in the Application Default Credentials file.
#'
#' The `gcs_read_*()`, `gcs_write_*()`, `gcs_list_objects()`,
#' `gcs_open_dataset()`, and transfer helpers in this package do not use this
#' global state. They fetch their own token with [gcs_token()] or use the
#' `token` argument.
#'
#' @param bucket Character string. The name of the GCS bucket to set as the
#'   global bucket for subsequent operations.
#'
#' @return The bucket name (invisibly).
#'
#' @examples
#' \dontrun{
#' # Instead of gcs_auth_bucket("my-project-data"):
#' googleCloudStorageR::gcs_auth(token = gcs_token())
#' googleCloudStorageR::gcs_global_bucket("my-project-data")
#' }
#'
#' @seealso [googleCloudStorageR::gcs_auth()] for more authentication options
#'
#' @importFrom googleCloudStorageR gcs_auth gcs_global_bucket
#' @export
gcs_auth_bucket <- function(bucket) {
  lifecycle::deprecate_warn(
    when = "0.4.0",
    what = "gcs_auth_bucket()",
    details = c(
      "i" = "ojoutils GCS helpers sign in on each call, so they no longer need it.",
      "i" = "To sign in googleCloudStorageR directly, use `googleCloudStorageR::gcs_auth(token = gcs_token())` and `googleCloudStorageR::gcs_global_bucket()`."
    )
  )

  token <- gcs_token(scopes = cloud_platform_scope)
  googleCloudStorageR::gcs_auth(token = token)
  googleCloudStorageR::gcs_global_bucket(bucket = bucket)
  invisible(bucket)
}

# Token ======================================================================

#' Fetch a token for Google Cloud Storage requests
#'
#' @description
#' Fetches an OAuth2 token for the GCS helpers in this package from Application
#' Default Credentials (ADC). The function checks two sources, in order:
#'
#' 1. The ADC file, read with [gargle::credentials_app_default()]. The file is
#'    `GOOGLE_APPLICATION_CREDENTIALS`, or `application_default_credentials.json`
#'    in the gcloud folder (`CLOUDSDK_CONFIG`).
#' 2. On Google Cloud, the service account attached to the machine, read with
#'    [gargle::credentials_gce()].
#'
#' The token belongs to whatever the ADC file holds. After `gcloud auth
#' application-default login --impersonate-service-account=<sa>`, it belongs to
#' that service account and has only its permissions. After `gcloud auth
#' application-default login` or `gcloud auth login --update-adc`, it belongs
#' to you and has all of your access.
#'
#' @details
#' Only a gargle that includes <https://github.com/r-lib/gargle/pull/311> reads
#' an impersonated ADC file. The opi Nix shell installs one. Outside it, install
#' the fork that carries that change with
#' `renv::install("anthonyokc/gargle@impersonated-adc")`
#' (<https://github.com/anthonyokc/gargle/tree/impersonated-adc>). With another
#' gargle, the function stops and says so.
#'
#' When neither `GOOGLE_APPLICATION_CREDENTIALS` nor `CLOUDSDK_CONFIG` is set and
#' no token can be fetched, the error also says that R read the default gcloud
#' folder: a project that sets `CLOUDSDK_CONFIG` in `.env` loads it through
#' direnv only when R starts in the project folder.
#'
#' When `CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT` names a service account but
#' the ADC file holds your own login, R runs with all of your access, so the
#' function warns once per session and names the command that fixes it. It also
#' warns when the ADC file impersonates a different account; the ADC file wins.
#' When no token can be fetched, it stops and names the same command.
#'
#' A token expires about one hour after it is fetched. The function keeps the
#' last token for the session and returns it again until 5 minutes before it
#' expires, so the GCS helpers do not fetch a token for every call. It fetches
#' a new token earlier when `scopes` change or the ADC file changes, for
#' example after another `gcloud auth application-default login`. If you pass
#' one token to many calls yourself, fetch a new one before it expires.
#'
#' @param scopes Character vector of OAuth scopes. Defaults to the
#'   cloud-platform scope, the only storage scope that gargle accepts for a user
#'   ADC file. With impersonation, the service account's roles limit what the
#'   token can do.
#'
#' @return A token object that the `token` argument of the GCS helpers accepts.
#'
#' @examples
#' \dontrun{
#' token <- gcs_token()
#' gcs_list_objects("my-project-data", prefix = "raw/", token = token)
#' }
#'
#' @export
gcs_token <- function(scopes = cloud_platform_scope) {
  path <- adc_file_path()
  adc_exists <- file.exists(path)
  account <- adc_impersonated_account(path)
  warn_adc_identity(account, adc_exists)

  cache_key <- gcs_token_cache_key(path, adc_exists, scopes)
  cache_entry <- gcs_token_cache$entry
  is_reusable <- !is.null(cache_entry) &&
    identical(cache_entry$key, cache_key) &&
    gcs_now() < cache_entry$expires_at - gcs_token_refresh_seconds

  if (is_reusable) {
    return(cache_entry$token)
  }

  token <- if (adc_exists) {
    gargle::credentials_app_default(scopes = scopes)
  } else {
    gargle::credentials_gce(scopes = scopes)
  }

  if (is.null(token)) {
    hint <- if (!is.na(account)) {
      impersonated_adc_hint()
    } else {
      # With CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT set, the hint names the
      # full impersonation command first, and it says that gcloud auth login
      # --update-adc does not act as the service account.
      adc_login_hint()
    }
    folder_hint <- default_gcloud_hint()
    cli::cli_abort(c(
      "Could not fetch a Google Cloud Storage token from {.file {path}}.",
      hint,
      folder_hint
    ))
  }

  gcs_token_cache$entry <- list(
    key = cache_key,
    token = token,
    expires_at = gcs_now() + gcs_token_lifetime(token)
  )

  token
}

# The last token that gcs_token() fetched in this session, with the key of
# its source and scopes and the time it expires.
gcs_token_cache <- new.env(parent = emptyenv())

# gcs_token() fetches a new token this many seconds before the cached one
# expires, so a request that starts with the cached token can finish.
gcs_token_refresh_seconds <- 300

# A new `gcloud auth application-default login` rewrites the ADC file, which
# changes its modification time and usually its size.
gcs_token_cache_key <- function(path, adc_exists, scopes) {
  source_key <- if (adc_exists) {
    paste(path, file.mtime(path), file.size(path))
  } else {
    "gce"
  }

  paste(c(source_key, scopes), collapse = "\n")
}

# The lifetime of a token in seconds. Google returns it as `expires_in` with
# a user, service account, or metadata server token. A token string, or a
# token without `expires_in`, is given one hour, the default lifetime of a
# Google access token.
gcs_token_lifetime <- function(token) {
  token_lifetime <- if (rlang::is_string(token)) {
    NULL
  } else {
    token$credentials$expires_in
  }

  if (is.null(token_lifetime)) {
    3600
  } else {
    as.numeric(token_lifetime)
  }
}

# The time at which `token` expires: the recorded time for the token that
# gcs_token() cached, or one token lifetime from now for any other token.
gcs_token_expires_at <- function(token) {
  cache_entry <- gcs_token_cache$entry

  if (!is.null(cache_entry) && identical(cache_entry$token, token)) {
    return(cache_entry$expires_at)
  }

  gcs_now() + gcs_token_lifetime(token)
}

gcs_now <- function() {
  Sys.time()
}

gcs_access_token <- function(token) {
  if (rlang::is_string(token)) {
    return(token)
  }

  access_token <- token$credentials$access_token

  if (!rlang::is_string(access_token) || !nzchar(access_token)) {
    cli::cli_abort(c(
      "{.arg token} has no access token.",
      "i" = "Pass a token from {.fn gcs_token} or an access token string."
    ))
  }

  access_token
}

# Requests ===================================================================

gcs_api_url <- "https://storage.googleapis.com/storage/v1"
gcs_upload_url <- "https://storage.googleapis.com/upload/storage/v1"

gcs_object_path <- function(bucket, object) {
  check_gcs_location(bucket, object)

  paste0(
    "b/",
    utils::URLencode(bucket, reserved = TRUE),
    "/o/",
    utils::URLencode(object, reserved = TRUE)
  )
}

check_gcs_location <- function(bucket, object = NULL, call = rlang::caller_env()) {
  if (!rlang::is_string(bucket) || !nzchar(bucket)) {
    cli::cli_abort("{.arg bucket} must be a non-empty string.", call = call)
  }

  if (!is.null(object) && (!rlang::is_string(object) || !nzchar(object))) {
    cli::cli_abort("{.arg object} must be a non-empty string.", call = call)
  }

  invisible(NULL)
}

# The transient errors in Google's Cloud Storage retry strategy
# (https://cloud.google.com/storage/docs/retry-strategy) are "HTTP 408, 429,
# and 5xx response codes" and "socket timeouts and TCP disconnects". Google's
# own C++ client retries exactly 408, 429, 500, 502, 503, and 504, plus lost
# connections, which gcs_request() retries with `retry_on_failure`.
#
# gargle::request_retry() retries 408, 429, 500, 502, and 503, and
# googleAuthR's retryRequest() retries 408, 429, and every 5xx. ojoutils calls
# neither, because both are built on httr and ojoutils sends requests with
# httr2.
#
# Other 5xx statuses, such as 501 Not Implemented and 505 HTTP Version Not
# Supported, refuse the request itself, so the same request fails again.
gcs_is_transient <- function(resp) {
  transient_statuses <- c(
    408, # Request Timeout: a slow request timed out; a new one can finish.
    429, # Too Many Requests: a rate limit, which clears after a wait.
    500, # Internal Server Error: a temporary fault inside GCS.
    502, # Bad Gateway: a Google front end could not reach a GCS server.
    503, # Service Unavailable: GCS is overloaded or restarting.
    504 # Gateway Timeout: a Google front end gave up waiting for a GCS server.
  )

  httr2::resp_status(resp) %in% transient_statuses
}

gcs_error_body <- function(resp) {
  message <- tryCatch(
    httr2::resp_body_json(resp)$error$message,
    error = function(error) NULL
  )

  if (is.null(message)) {
    return(NULL)
  }

  paste("GCS:", message)
}

gcs_request <- function(url, token, max_tries = 5) {
  access_token <- gcs_access_token(token)

  # `retry_on_failure` retries a dropped connection or a socket timeout, which
  # Google's retry strategy lists as transient:
  # https://cloud.google.com/storage/docs/retry-strategy
  httr2::request(url) |>
    httr2::req_auth_bearer_token(access_token) |>
    httr2::req_retry(
      max_tries = max_tries,
      is_transient = gcs_is_transient,
      retry_on_failure = TRUE
    ) |>
    httr2::req_error(body = gcs_error_body)
}

gcs_object_metadata <- function(bucket, object, resource) {
  list(
    path = paste0("gs://", bucket, "/", object),
    md5_hash = resource$md5Hash,
    generation = resource$generation,
    size = resource$size,
    updated = resource$updated
  )
}

# Checksums ==================================================================

# MD5 hash and CRC32C checksum in the base64 form that GCS uses in `md5Hash`,
# `crc32c`, and the `X-Goog-Hash` header:
# https://cloud.google.com/storage/docs/data-validation
gcs_md5 <- function(bytes) {
  openssl::md5(bytes) |>
    openssl::base64_encode()
}

# The `X-Goog-Hash` value that asks GCS to check an upload against its MD5 hash.
gcs_md5_header <- function(bytes) {
  md5_hash <- gcs_md5(bytes)

  paste0("md5=", md5_hash)
}

# digest returns the CRC32C (Castagnoli) checksum as 8 hexadecimal digits;
# GCS encodes its 4 big-endian bytes in base64.
gcs_crc32c <- function(bytes) {
  crc_hex <- digest::digest(bytes, algo = "crc32c", serialize = FALSE)
  byte_starts <- c(
    1,
    3,
    5,
    7
  )

  substring(crc_hex, byte_starts, byte_starts + 1) |>
    strtoi(base = 16L) |>
    as.raw() |>
    openssl::base64_encode()
}

# The hashes in a response's `x-goog-hash` headers, such as
# `crc32c=n03x6A==,md5=Ojk9c3dhfxgoKVVHYwFbHQ==`, as a list with `md5` and
# `crc32c`. A hash that GCS did not send is NULL.
gcs_response_hashes <- function(resp) {
  headers_list <- httr2::resp_headers(resp)
  header_names <- names(headers_list) |>
    tolower()
  is_hash_header <- header_names == "x-goog-hash"
  hash_pairs <- headers_list[is_hash_header] |>
    unlist(use.names = FALSE) |>
    as.character() |>
    strsplit(",", fixed = TRUE) |>
    unlist(use.names = FALSE) |>
    trimws()
  hash_names <- sub("=.*$", "", hash_pairs)
  hash_values <- sub("^[^=]*=", "", hash_pairs)

  list(
    md5 = hash_values[hash_names == "md5"][1],
    crc32c = hash_values[hash_names == "crc32c"][1]
  ) |>
    purrr::map(function(hash_value) {
      if (is.na(hash_value)) {
        return(NULL)
      }

      hash_value
    })
}

# Compares downloaded bytes with the hash that GCS sent, as Google's data
# validation guidance recommends:
# https://cloud.google.com/storage/docs/data-validation
# The MD5 hash comes first; a composite object has only a CRC32C checksum.
# Without either hash, nothing is checked. GCS hashes the bytes it stores, so
# an object stored with a content encoding such as gzip, which GCS may serve
# decompressed, cannot be checked either.
check_gcs_download_hash <- function(resp, object_bytes, bucket, object) {
  stored_encoding <- httr2::resp_header(
    resp,
    "x-goog-stored-content-encoding",
    default = "identity"
  )

  if (stored_encoding != "identity") {
    return()
  }

  hash_list <- gcs_response_hashes(resp)

  if (!is.null(hash_list$md5)) {
    hash_name <- "MD5 hash"
    expected_hash <- hash_list$md5
    received_hash <- gcs_md5(object_bytes)
  } else if (!is.null(hash_list$crc32c)) {
    hash_name <- "CRC32C checksum"
    expected_hash <- hash_list$crc32c
    received_hash <- gcs_crc32c(object_bytes)
  } else {
    return()
  }

  if (!identical(received_hash, expected_hash)) {
    cli::cli_abort(c(
      "The bytes downloaded from {.val {object}} in bucket {.val {bucket}} do not match the {hash_name} that GCS sent.",
      "i" = "The bytes changed in transit. Download the object again."
    ))
  }

  invisible(NULL)
}

# GCS answers 400 and stores nothing when the MD5 hash in `X-Goog-Hash` does
# not match the bytes it received:
# https://cloud.google.com/storage/docs/data-validation
# Any other 400 keeps the error that GCS returned.
stop_gcs_checksum_rejection <- function(error, bucket, object) {
  gcs_message <- gcs_error_body(error$resp)

  if (is.null(gcs_message) || !grepl("MD5", gcs_message, ignore.case = TRUE)) {
    rlang::cnd_signal(error)
  }

  cli::cli_abort(
    c(
      "GCS rejected the upload of {.val {object}} to bucket {.val {bucket}}: the bytes it received do not match their MD5 hash.",
      "i" = "The bytes changed in transit, and GCS stored nothing. Run the upload again."
    ),
    parent = error
  )
}

# Raw Transfer ===============================================================

#' Upload raw bytes to Google Cloud Storage
#'
#' @description
#' Uploads a raw vector to one GCS object, with a single media upload request
#' or a resumable upload.
#'
#' @details
#' `upload_type` selects the upload method:
#'
#' - `"media"` sends the whole object in one request.
#' - `"resumable"` starts an upload session and sends the object in chunks of
#'   `chunk_size` bytes. When a chunk fails with status 408, 429, 500, 502,
#'   503, or 504, or with a connection error, the function waits a random 1
#'   to 2, 1 to 4, 1 to 8, ... seconds (at most 60), asks GCS how many bytes
#'   it already holds, and resumes from there, up to `max_tries` times per chunk.
#' - `"auto"` (the default) uses a resumable upload when `raw` is larger than
#'   `resumable_threshold` bytes, and a media upload otherwise.
#'
#' A media upload makes up to `max_tries` attempts on the same statuses, and
#' when the connection drops or times out. These are the
#' transient errors in Google's
#' [retry strategy](https://cloud.google.com/storage/docs/retry-strategy).
#' Any other error status stops with the message that GCS returned.
#'
#' The upload sends the MD5 hash of `raw` in the `X-Goog-Hash` header, as
#' Google's [data validation](https://cloud.google.com/storage/docs/data-validation)
#' guidance describes: with the one request of a media upload, and with the
#' final chunk of a resumable upload. When the bytes that GCS receives do not
#' match it, GCS answers 400 and stores nothing, and the function stops
#' instead of retrying.
#'
#' Every upload sends a generation precondition (`ifGenerationMatch`), so a
#' retried request cannot replace an object that another request stored, as
#' Google's
#' [request preconditions](https://cloud.google.com/storage/docs/request-preconditions)
#' guidance recommends:
#'
#' - If `overwrite = FALSE`, the precondition is `0`, so GCS stores the object
#'   only when no object of that name exists.
#' - If `overwrite = TRUE`, the function first reads the object's metadata. The
#'   precondition is the object's current generation, or `0` when GCS answers
#'   404, so GCS stores the object only when no other writer changed it after
#'   that read. If the read answers 403 because the account cannot read objects
#'   (for example it has only `roles/storage.objectCreator`), the upload sends
#'   no precondition, as uploads did before ojoutils 0.4.0, and the function
#'   shows a message once per session for each bucket. A retried upload can
#'   then save the object twice. Granting `storage.objects.get`, for example
#'   through `roles/storage.objectViewer` or `roles/storage.objectUser`, turns
#'   the precondition back on. Any other error from the read stops the upload.
#'
#' Retries send the same precondition. A media upload sends it with the
#' request, and a resumable upload sends it when the session starts. When GCS
#' refuses the upload with status 412, at the media request, at the session
#' start, or at the final chunk, the function reads the stored object's
#' metadata and compares its MD5 hash with the MD5 hash of `raw`:
#'
#' - If the hashes match, an earlier attempt or another writer stored the same
#'   bytes, and the function returns the stored object's metadata.
#' - If they differ and `overwrite = FALSE`, the function stops, because GCS
#'   already holds different content.
#' - If they differ and `overwrite = TRUE`, the function stops, because another
#'   writer changed the object after the function read it. Running the upload
#'   again replaces the object.
#' - If the stored object is a composite object, it has no MD5 hash, so the
#'   function stops and says that it cannot compare the bytes.
#'
#' Both methods hold the whole object in memory. A resumable upload limits how
#' much is resent after a failure; it does not reduce memory use.
#'
#' @param raw Raw vector to upload.
#' @param bucket Character string. The destination bucket.
#' @param object Character string. The destination object name, such as
#'   `"processed/profile.parquet"`.
#' @param content_type Character string. The MIME type that GCS records for
#'   the object.
#' @param overwrite Logical. If `TRUE` (the default), replace the object unless
#'   another writer changes it during the upload. If `FALSE`, stop when the
#'   object already exists with different content. Both settings send a
#'   generation precondition, as Google's
#'   [request preconditions](https://cloud.google.com/storage/docs/request-preconditions)
#'   guidance recommends; see Details. With `TRUE`, an account that cannot
#'   read objects uploads without a precondition.
#' @param upload_type `"auto"`, `"media"`, or `"resumable"`.
#' @param resumable_threshold Number of bytes above which `"auto"` uses a
#'   resumable upload. Defaults to 5 MiB.
#' @param chunk_size Number of bytes per resumable chunk. Must be a positive
#'   multiple of 256 KiB (262,144 bytes), as GCS requires. Defaults to 8 MiB.
#' @param max_tries Number of attempts per request or chunk.
#' @param token A token from [gcs_token()] or an access token string.
#'
#' @return A list with the `path`, `md5_hash`, `generation`, `size`, and
#'   `updated` values that GCS returned for the new object.
#'
#' @examples
#' \dontrun{
#' charToRaw("hello") |>
#'   gcs_upload_raw("my-project-data", "notes/hello.txt", "text/plain")
#'
#' # Force a resumable upload for an unreliable connection
#' parquet_raw(mtcars) |>
#'   gcs_upload_raw("my-project-data", "output/mtcars.parquet", upload_type = "resumable")
#' }
#'
#' @export
gcs_upload_raw <- function(
  raw,
  bucket,
  object,
  content_type = "application/octet-stream",
  overwrite = TRUE,
  upload_type = c(
    "auto",
    "media",
    "resumable"
  ),
  resumable_threshold = 5 * 1024^2,
  chunk_size = 8 * 1024^2,
  max_tries = 5,
  token = gcs_token()
) {
  check_gcs_location(bucket, object)
  upload_type <- rlang::arg_match(upload_type)

  if (!is.raw(raw)) {
    cli::cli_abort("{.arg raw} must be a raw vector, not {.obj_type_friendly {raw}}.")
  }

  if (!rlang::is_bool(overwrite)) {
    cli::cli_abort("{.arg overwrite} must be `TRUE` or `FALSE`.")
  }

  check_chunk_size(chunk_size)

  if (upload_type == "auto") {
    upload_type <- if (length(raw) > resumable_threshold) {
      "resumable"
    } else {
      "media"
    }
  }

  generation <- gcs_upload_generation(bucket, object, overwrite, token)

  resource <- tryCatch(
    {
      if (upload_type == "media") {
        gcs_upload_media(
          raw,
          bucket,
          object,
          content_type,
          generation,
          max_tries,
          token
        )
      } else {
        gcs_upload_resumable(
          raw,
          bucket,
          object,
          content_type,
          generation,
          chunk_size,
          max_tries,
          token
        )
      }
    },
    httr2_http_400 = function(error) {
      stop_gcs_checksum_rejection(error, bucket, object)
    },
    httr2_http_412 = function(error) {
      gcs_matching_object(raw, bucket, object, overwrite, token, error)
    }
  )

  gcs_object_metadata(bucket, object, resource)
}

# The `ifGenerationMatch` value that every upload sends, so that a retried
# request cannot replace an object that another request stored. Google's
# request preconditions guidance recommends it:
# https://cloud.google.com/storage/docs/request-preconditions
#
# With `overwrite = FALSE`, `0` lets GCS store the object only when no object
# of that name exists. With `overwrite = TRUE`, the object's current
# generation lets GCS replace only the object that this read found; `0` when
# GCS answers 404 because the object does not exist yet. When GCS answers 403
# because the account cannot read objects, the function returns NULL, and
# httr2::req_url_query() then sends no `ifGenerationMatch`. Any other error
# stops the upload.
gcs_upload_generation <- function(bucket, object, overwrite, token) {
  if (!overwrite) {
    return("0")
  }

  tryCatch(
    {
      resource <- gcs_object_resource(bucket, object, token)
      resource$generation
    },
    httr2_http_404 = function(error) "0",
    httr2_http_403 = function(error) {
      inform_upload_without_precondition(bucket)
      NULL
    }
  )
}

# Shown once per session for each bucket.
inform_upload_without_precondition <- function(bucket) {
  cli::cli_inform(
    c(
      "This account cannot read objects in bucket {.val {bucket}}, so uploads there send no generation precondition.",
      "i" = "A retried upload can save the file twice.",
      "i" = "Grant {.code storage.objects.get}, for example through {.code roles/storage.objectViewer} or {.code roles/storage.objectUser}, to protect retries."
    ),
    .frequency = "once",
    .frequency_id = paste0("ojoutils_gcs_no_precondition_", bucket)
  )
}

gcs_object_resource <- function(bucket, object, token) {
  object_path <- gcs_object_path(bucket, object)
  object_url <- paste0(gcs_api_url, "/", object_path)

  gcs_request(object_url, token) |>
    httr2::req_perform() |>
    httr2::resp_body_json()
}

check_chunk_size <- function(chunk_size, call = rlang::caller_env()) {
  quantum <- 256 * 1024
  is_valid <- rlang::is_scalar_double(chunk_size) || rlang::is_scalar_integer(chunk_size)

  if (!is_valid || is.na(chunk_size) || chunk_size <= 0 || chunk_size %% quantum != 0) {
    cli::cli_abort(
      "{.arg chunk_size} must be a positive multiple of 262,144 bytes (256 KiB).",
      call = call
    )
  }

  invisible(chunk_size)
}

gcs_bucket_upload_url <- function(bucket) {
  paste0(
    gcs_upload_url,
    "/b/",
    utils::URLencode(bucket, reserved = TRUE),
    "/o"
  )
}

gcs_upload_media <- function(
  raw,
  bucket,
  object,
  content_type,
  generation,
  max_tries,
  token
) {
  url <- gcs_bucket_upload_url(bucket)

  # GCS checks the bytes against this MD5 hash before it stores them.
  upload_hash <- gcs_md5_header(raw)

  gcs_request(url, token, max_tries = max_tries) |>
    httr2::req_url_query(
      uploadType = "media",
      name = object,
      ifGenerationMatch = generation
    ) |>
    httr2::req_headers(`X-Goog-Hash` = upload_hash) |>
    httr2::req_body_raw(raw, type = content_type) |>
    httr2::req_perform() |>
    httr2::resp_body_json()
}

# GCS refuses an upload with status 412 when the object's generation no longer
# matches the precondition. If that refusal answers a retry, an earlier
# attempt stored the object but its response was lost. When the stored object
# has the MD5 hash of `raw`, its resource is returned as the upload result;
# otherwise the function stops.
gcs_matching_object <- function(raw, bucket, object, overwrite, token, error) {
  resource <- gcs_object_resource(bucket, object, token)
  upload_md5 <- gcs_md5(raw)
  replace_hint <- if (overwrite) {
    c(
      "i" = "Run the upload again to replace it."
    )
  } else {
    c(
      "i" = "Set {.code overwrite = TRUE} to replace it."
    )
  }

  # A composite object has a CRC32C checksum but no MD5 hash.
  if (is.null(resource$md5Hash)) {
    cli::cli_abort(
      c(
        "GCS refused the upload of {.val {object}} in bucket {.val {bucket}}, and the stored object is a composite object without an MD5 hash.",
        "i" = "ojoutils cannot tell whether it holds the uploaded bytes.",
        replace_hint
      ),
      parent = error
    )
  }

  if (identical(resource$md5Hash, upload_md5)) {
    return(resource)
  }

  if (overwrite) {
    cli::cli_abort(
      c(
        "Another writer changed {.val {object}} in bucket {.val {bucket}} after ojoutils read it.",
        replace_hint
      ),
      parent = error
    )
  }

  cli::cli_abort(
    c(
      "GCS already holds {.val {object}} in bucket {.val {bucket}} with different content.",
      replace_hint
    ),
    parent = error
  )
}

# Resumable Upload ============================================================

#' Upload raw bytes through a GCS resumable upload session
#'
#' @return The object resource that GCS returned for the final chunk.
#' @noRd
gcs_upload_resumable <- function(
  raw,
  bucket,
  object,
  content_type,
  generation,
  chunk_size,
  max_tries,
  token
) {
  total_size <- length(raw)
  session_url <- start_gcs_upload_session(
    bucket,
    object,
    content_type,
    total_size,
    generation,
    max_tries,
    token
  )
  # GCS checks the whole object against the hash on the final chunk:
  # https://cloud.google.com/storage/docs/data-validation
  upload_hash <- gcs_md5_header(raw)

  # An empty object finishes with one request that declares the size.
  if (total_size == 0) {
    empty_chunk <- raw()
    final_resp <- send_gcs_upload_chunk(
      session_url,
      empty_chunk,
      0,
      total_size,
      upload_hash,
      token
    )
    final_resource <- httr2::resp_body_json(final_resp)
    return(final_resource)
  }

  next_byte <- 0

  repeat {
    chunk_end <- min(next_byte + chunk_size, total_size)
    chunk <- raw[seq.int(next_byte + 1, chunk_end)]
    chunk_result <- send_gcs_chunk_with_retry(
      session_url,
      chunk,
      next_byte,
      total_size,
      upload_hash,
      max_tries,
      token
    )

    if (chunk_result$complete) {
      return(chunk_result$resource)
    }

    next_byte <- chunk_result$next_byte
  }
}

start_gcs_upload_session <- function(
  bucket,
  object,
  content_type,
  total_size,
  generation,
  max_tries,
  token
) {
  metadata_list <- list(
    name = object,
    contentType = content_type
  )

  upload_url <- gcs_bucket_upload_url(bucket)

  # Every chunk and chunk retry goes to the session that this request starts,
  # so the upload never sends a second precondition.
  session_url <- gcs_request(upload_url, token, max_tries = max_tries) |>
    httr2::req_url_query(
      uploadType = "resumable",
      ifGenerationMatch = generation
    ) |>
    httr2::req_headers(
      `X-Upload-Content-Type` = content_type,
      `X-Upload-Content-Length` = format(total_size, scientific = FALSE)
    ) |>
    httr2::req_body_json(metadata_list) |>
    httr2::req_perform() |>
    httr2::resp_header("location")

  if (is.null(session_url) || !nzchar(session_url)) {
    cli::cli_abort("GCS did not return a resumable upload session URL.")
  }

  session_url
}

#' Send one chunk, and resume after a transient failure
#'
#' @return A list with `complete`, `resource` (when complete), and
#'   `next_byte`, the zero-based offset of the next byte to send.
#' @noRd
send_gcs_chunk_with_retry <- function(
  session_url,
  chunk,
  start_byte,
  total_size,
  upload_hash,
  max_tries,
  token
) {
  for (attempt in seq_len(max_tries)) {
    resp <- tryCatch(
      send_gcs_upload_chunk(
        session_url,
        chunk,
        start_byte,
        total_size,
        upload_hash,
        token
      ),
      httr2_failure = function(error) NULL
    )

    if (!is.null(resp) && !gcs_is_transient(resp)) {
      chunk_end_byte <- start_byte + length(chunk)
      chunk_result_list <- read_gcs_chunk_response(resp, chunk_end_byte)
      return(chunk_result_list)
    }

    if (attempt == max_tries) {
      break
    }

    gcs_wait_before_retry(attempt)

    # Ask GCS how much it holds; it may have stored part of the failed chunk.
    # A status check that loses its connection uses up this attempt only.
    status_resp <- tryCatch(
      query_gcs_upload_status(session_url, total_size, token),
      httr2_failure = function(error) NULL
    )

    if (is.null(status_resp)) {
      next
    }

    status_result_list <- read_gcs_chunk_response(status_resp, start_byte)

    if (status_result_list$complete || status_result_list$next_byte > start_byte) {
      return(status_result_list)
    }
  }

  cli::cli_abort(
    "The resumable upload failed {max_tries} time{?s} at byte {format(start_byte, big.mark = ',')}."
  )
}

# Exponential backoff with jitter, as Google's retry strategy recommends
# (https://cloud.google.com/storage/docs/retry-strategy, "Exponential backoff
# algorithm"), so that a 429 or 503 response is not followed by an immediate
# resend and many clients do not resend at once. The wait is a uniform draw
# from 1 to 2^attempt seconds, at most 60, as in httr2's default backoff,
# which the media upload and the session start use: 1 to 2, 1 to 4, 1 to 8,
# ... seconds.
gcs_wait_before_retry <- function(attempt) {
  gcs_backoff_seconds(attempt) |>
    gcs_sleep()
}

gcs_backoff_seconds <- function(attempt) {
  ceiling_seconds <- 2^attempt

  stats::runif(1, min = 1, max = ceiling_seconds) |>
    min(60) |>
    round(1)
}

gcs_sleep <- function(seconds) {
  Sys.sleep(seconds)
}

# The final chunk carries `upload_hash`, the MD5 hash of the whole object.
send_gcs_upload_chunk <- function(
  session_url,
  chunk,
  start_byte,
  total_size,
  upload_hash,
  token
) {
  total_text <- format(total_size, scientific = FALSE)
  content_range <- if (length(chunk) == 0) {
    paste0("bytes */", total_text)
  } else {
    paste0(
      "bytes ",
      format(start_byte, scientific = FALSE),
      "-",
      format(start_byte + length(chunk) - 1, scientific = FALSE),
      "/",
      total_text
    )
  }

  is_final_chunk <- start_byte + length(chunk) == total_size
  final_hash <- if (is_final_chunk) {
    upload_hash
  } else {
    NULL
  }

  gcs_session_request(session_url, token) |>
    httr2::req_headers(
      `Content-Range` = content_range,
      `X-Goog-Hash` = final_hash
    ) |>
    httr2::req_body_raw(chunk) |>
    httr2::req_perform()
}

query_gcs_upload_status <- function(session_url, total_size, token) {
  total_text <- format(total_size, scientific = FALSE)
  status_range <- paste0("bytes */", total_text)
  empty_body <- raw()

  gcs_session_request(session_url, token) |>
    httr2::req_headers(`Content-Range` = status_range) |>
    httr2::req_body_raw(empty_body) |>
    httr2::req_perform()
}

# Requests to a session URL: PUT, no redirects, and status 308 ("Resume
# Incomplete") and transient errors returned to the caller instead of raised.
gcs_session_request <- function(session_url, token) {
  access_token <- gcs_access_token(token)

  httr2::request(session_url) |>
    httr2::req_method("PUT") |>
    httr2::req_auth_bearer_token(access_token) |>
    httr2::req_options(followlocation = FALSE) |>
    httr2::req_error(
      is_error = function(resp) {
        status <- httr2::resp_status(resp)
        status >= 400 && !gcs_is_transient(resp)
      },
      body = gcs_error_body
    )
}

#' Read a chunk or status response
#'
#' Status 200 or 201 completes the upload. Status 308 reports the stored
#' bytes in its `Range` header, such as `bytes=0-524287`; without a `Range`
#' header GCS holds no bytes.
#'
#' @return A list with `complete`, `resource`, and `next_byte`.
#' @noRd
read_gcs_chunk_response <- function(resp, fallback_next_byte) {
  status <- httr2::resp_status(resp)
  complete_statuses <- c(
    200,
    201
  )

  if (status %in% complete_statuses) {
    return(list(
      complete = TRUE,
      resource = httr2::resp_body_json(resp),
      next_byte = NA_real_
    ))
  }

  if (status == 308) {
    range_header <- httr2::resp_header(resp, "range")
    stored_end <- if (is.null(range_header)) {
      NULL
    } else {
      stringr::str_match(range_header, "^bytes=0-([0-9]+)$")[, 2]
    }

    if (!is.null(stored_end) && is.na(stored_end)) {
      cli::cli_abort(
        "GCS returned a {.field Range} header that the upload cannot read: {.val {range_header}}."
      )
    }

    next_byte <- if (is.null(stored_end)) {
      0
    } else {
      as.numeric(stored_end) + 1
    }

    return(list(
      complete = FALSE,
      resource = NULL,
      next_byte = next_byte
    ))
  }

  list(
    complete = FALSE,
    resource = NULL,
    next_byte = fallback_next_byte
  )
}

#' Download a Google Cloud Storage object as raw bytes
#'
#' @description
#' Downloads the content of one GCS object into memory.
#'
#' @details
#' The request makes up to 5 attempts when GCS returns status 408, 429, 500,
#' 502, 503, or 504, or when the connection drops or times out. These are the
#' transient errors in Google's
#' [retry strategy](https://cloud.google.com/storage/docs/retry-strategy).
#' Any other error status stops with the message that GCS returned.
#'
#' The function checks the downloaded bytes against the hash that GCS sends in
#' the `x-goog-hash` header, as Google's
#' [data validation](https://cloud.google.com/storage/docs/data-validation)
#' guidance recommends: the MD5 hash when the object has one, and otherwise
#' the CRC32C checksum, which is all that a composite object has. When they
#' differ, the function stops. It checks nothing when GCS sends neither hash,
#' or when the object is stored with a content encoding such as gzip, because
#' GCS hashes the stored bytes and can serve them decompressed.
#' @inheritParams gcs_upload_raw
#' @param object Character string. The name of the object to download.
#'
#' @return A raw vector with the object content.
#'
#' @examples
#' \dontrun{
#' bytes <- gcs_download_raw("my-project-data", "notes/hello.txt")
#' rawToChar(bytes)
#' }
#'
#' @export
gcs_download_raw <- function(bucket, object, token = gcs_token()) {
  # Build the query into the string: req_url_query() re-parses the URL and
  # decodes the %2F separators that the JSON API requires in object names.
  object_path <- gcs_object_path(bucket, object)
  url <- paste0(gcs_api_url, "/", object_path, "?alt=media")

  resp <- gcs_request(url, token) |>
    httr2::req_perform()

  # A zero-byte object has no response body, and resp_body_raw() refuses one.
  object_bytes <- if (httr2::resp_has_body(resp)) {
    httr2::resp_body_raw(resp)
  } else {
    raw()
  }

  check_gcs_download_hash(resp, object_bytes, bucket, object)

  object_bytes
}

# Reads =======================================================================

# The source that the arrow readers read one object from. With GCS support,
# arrow streams the object through its GCS filesystem, and checking what it
# reads is arrow's job: ojoutils sees no bytes, and arrow often reads byte
# ranges, which GCS's whole-object hashes cannot check
# (https://cloud.google.com/storage/docs/data-validation). Without GCS
# support, the object is downloaded into memory with gcs_download_raw(),
# which checks its hash.
gcs_read_source <- function(bucket, object, token) {
  if (!arrow::arrow_with_gcs()) {
    object_bytes <- gcs_download_raw(bucket, object, token = token)
    return(object_bytes)
  }

  check_gcs_location(bucket, object)
  filesystem <- gcs_arrow_filesystem(token)

  paste0(bucket, "/", object) |>
    filesystem$path()
}

# arrow's GCS filesystem, authenticated with the same token as the other
# helpers instead of the credentials that arrow would look up itself. arrow
# requires the time at which the token expires.
gcs_arrow_filesystem <- function(token) {
  arrow::GcsFileSystem$create(
    access_token = gcs_access_token(token),
    expiration = gcs_token_expires_at(token)
  )
}

# Listing ====================================================================

#' List objects in a Google Cloud Storage bucket
#'
#' @description
#' Lists all object names in a GCS bucket, optionally filtered by a prefix.
#' Returns a character vector of object names.
#'
#' @details
#' The function requests up to 1,000 names per page and follows
#' `nextPageToken` until GCS returns no further page, so the result includes
#' every matching object.
#'
#' The prefix parameter can be used to filter results to objects within a
#' specific "folder" or matching a specific pattern. Note that GCS uses a
#' flat namespace, so prefixes simulate directory structures.
#'
#' @inheritParams gcs_upload_raw
#' @param bucket Character string. The name of the GCS bucket to list objects from.
#' @param prefix Character string (optional). A prefix to filter objects. Only
#'   objects whose names begin with this prefix will be returned.
#'
#' @return A character vector of object names in the bucket. The vector is
#'   empty when no object matches.
#'
#' @examples
#' \dontrun{
#' # List all objects in a bucket
#' all_objects <- gcs_list_objects("my-project-data")
#'
#' # List objects in a specific "folder"
#' csv_files <- gcs_list_objects("my-project-data", prefix = "raw/")
#' }
#'
#' @export
gcs_list_objects <- function(bucket, prefix = NULL, token = gcs_token()) {
  check_gcs_location(bucket)

  if (!is.null(prefix) && !rlang::is_string(prefix)) {
    cli::cli_abort("{.arg prefix} must be `NULL` or a string.")
  }

  url <- paste0(
    gcs_api_url,
    "/b/",
    utils::URLencode(bucket, reserved = TRUE),
    "/o"
  )

  request <- gcs_request(url, token) |>
    httr2::req_url_query(
      prefix = prefix,
      fields = "items(name),nextPageToken",
      maxResults = 1000
    )

  pages <- httr2::req_perform_iterative(
    request,
    next_req = httr2::iterate_with_cursor(
      param_name = "pageToken",
      resp_param_value = function(resp) httr2::resp_body_json(resp)$nextPageToken
    ),
    max_reqs = Inf,
    on_error = "stop"
  )

  name_type <- character()

  pages |>
    purrr::map(
      function(resp) {
        httr2::resp_body_json(resp)$items |>
          purrr::map_chr("name")
      }
    ) |>
    purrr::list_c(ptype = name_type)
}

# Serialization ==============================================================

arrow_to_raw <- function(write_function, data, ...) {
  if (!is.data.frame(data)) {
    cli::cli_abort("{.arg data} must be a data frame, not {.obj_type_friendly {data}}.")
  }

  sink <- arrow::BufferOutputStream$create()
  write_function(data, sink, ...)

  sink$finish()$data() |>
    as.raw()
}

#' Serialize a data frame to Parquet bytes
#'
#' @description
#' Writes a data frame to an in-memory Parquet file and returns its bytes.
#'
#' @param data A data frame.
#' @param ... Additional arguments passed to [arrow::write_parquet()].
#'
#' @return A raw vector that holds a complete Parquet file.
#'
#' @examples
#' bytes <- parquet_raw(data.frame(x = 1:3))
#' arrow::read_parquet(bytes)
#'
#' @export
parquet_raw <- function(data, ...) {
  arrow_to_raw(arrow::write_parquet, data, ...)
}

# Parquet ====================================================================

#' Read a Parquet file from Google Cloud Storage
#'
#' @description
#' Reads one Parquet object from GCS into a data frame.
#'
#' @inherit gcs_read_csv details
#' @inheritParams gcs_download_raw
#' @param object Character string. The name of the Parquet object.
#' @param ... Additional arguments passed to [arrow::read_parquet()], such as
#'   `col_select` or `as_data_frame`.
#'
#' @return A tibble, or an Arrow Table when `as_data_frame = FALSE`.
#'
#' @examples
#' \dontrun{
#' profile <- gcs_read_parquet("my-project-data", "processed/profile.parquet")
#'
#' # Read two columns. When arrow streams the object, it reads only the bytes
#' # of those columns from GCS.
#' admissions <- gcs_read_parquet(
#'   "my-project-data",
#'   "processed/profile.parquet",
#'   col_select = c(doc_num, admit_date)
#' )
#'
#' # Keep an Arrow Table instead of converting it to a tibble
#' profile_table <- gcs_read_parquet(
#'   "my-project-data",
#'   "processed/profile.parquet",
#'   as_data_frame = FALSE
#' )
#' }
#'
#' @export
gcs_read_parquet <- function(bucket, object, token = gcs_token(), ...) {
  gcs_read_source(bucket, object, token) |>
    arrow::read_parquet(...)
}

#' Write a data frame to Google Cloud Storage as Parquet
#'
#' @description
#' Serializes a data frame to Parquet in memory and uploads it to one GCS
#' object. No temporary file is written.
#'
#' @inherit gcs_upload_raw details
#' @inheritParams gcs_upload_raw
#' @param data A data frame to write.
#' @param meta Logical. If `TRUE`, return the object metadata. If `FALSE`,
#'   return the GCS path invisibly.
#' @param ... Additional arguments passed to [arrow::write_parquet()].
#'
#' @return If `meta = TRUE`, the list that [gcs_upload_raw()] returns. If
#'   `meta = FALSE`, the GCS path (invisibly).
#'
#' @examples
#' \dontrun{
#' gcs_write_parquet(mtcars, "my-project-data", "output/mtcars.parquet")
#' }
#'
#' @export
gcs_write_parquet <- function(
  data,
  bucket,
  object,
  meta = FALSE,
  overwrite = TRUE,
  upload_type = c(
    "auto",
    "media",
    "resumable"
  ),
  token = gcs_token(),
  ...
) {
  upload_type <- rlang::arg_match(upload_type)

  metadata_list <- parquet_raw(data, ...) |>
    gcs_upload_raw(
      bucket = bucket,
      object = object,
      content_type = "application/vnd.apache.parquet",
      overwrite = overwrite,
      upload_type = upload_type,
      token = token
    )

  if (meta) {
    return(metadata_list)
  }

  invisible(metadata_list$path)
}

# CSV ========================================================================

#' Read a CSV file from Google Cloud Storage
#'
#' @description
#' Reads a CSV file from Google Cloud Storage into a data frame using the
#' arrow package for efficient reading.
#'
#' @details
#' When arrow was built with GCS support ([arrow::arrow_with_gcs()]), arrow
#' streams the object from GCS through its GCS filesystem, authenticated with
#' `token`. The object is not copied into memory or written to disk, and
#' arrow retries failed requests for up to 15 seconds. Without GCS support,
#' the object is downloaded into memory with [gcs_download_raw()] first (and
#' ojoutils warns on load), which needs memory equal to the object size.
#'
#' @section Column names:
#' By default, `gcs_read_csv()` converts column names to snake_case with
#' [janitor::clean_names()] and warns that this cleaning is deprecated.
#' ojoutils 0.5.0 moves the cleaning out of `gcs_read_csv()`. To keep clean
#' names, pipe the result into [janitor::clean_names()]. To get the 0.5.0
#' behavior now, pass `clean_names = FALSE`, which keeps the names that the
#' file stores and does not warn.
#'
#' @inheritParams gcs_download_raw
#' @param bucket Character string. The name of the GCS bucket containing the file.
#' @param object Character string. The path to the CSV file within the bucket.
#' @param clean_names Logical. If `TRUE` (default), column names are cleaned
#'   with [janitor::clean_names()], with a deprecation warning. If `FALSE`,
#'   the names that the file stores are kept. See the Column names section.
#' @param ... Additional arguments passed to [arrow::read_csv_arrow()], such
#'   as `col_select` or `as_data_frame`.
#'
#' @return A tibble, or an Arrow Table when `as_data_frame = FALSE`.
#'
#' @examples
#' \dontrun{
#' # Keep the names that the file stores, as ojoutils 0.5.0 will
#' data <- gcs_read_csv("my-project-data", "raw/customers.csv", clean_names = FALSE)
#'
#' # Convert the column names to snake_case
#' data <- gcs_read_csv(
#'   "my-project-data",
#'   "raw/customers.csv",
#'   clean_names = FALSE
#' ) |>
#'   janitor::clean_names()
#'
#' # Keep two columns. arrow still reads the whole CSV object.
#' data <- gcs_read_csv(
#'   "my-project-data",
#'   "raw/customers.csv",
#'   clean_names = FALSE,
#'   col_select = c(customer_id, signup_date)
#' )
#'
#' # Keep an Arrow Table instead of converting it to a tibble
#' customer_table <- gcs_read_csv(
#'   "my-project-data",
#'   "raw/customers.csv",
#'   clean_names = FALSE,
#'   as_data_frame = FALSE
#' )
#' }
#'
#' @seealso [arrow::read_csv_arrow()] for reading options
#'
#' @importFrom arrow read_csv_arrow
#' @importFrom janitor clean_names
#' @export
gcs_read_csv <- function(
  bucket,
  object,
  clean_names = TRUE,
  token = gcs_token(),
  ...
) {
  if (!rlang::is_bool(clean_names)) {
    cli::cli_abort("{.arg clean_names} must be `TRUE` or `FALSE`.")
  }

  csv_data <- gcs_read_source(bucket, object, token) |>
    arrow::read_csv_arrow(...)

  if (!clean_names) {
    return(csv_data)
  }

  # ojoutils 0.5.0 removes this cleaning and deprecates `clean_names` itself,
  # and a later release removes the argument. Until 0.5.0, passing
  # `clean_names = FALSE` does not warn.
  lifecycle::deprecate_warn(
    when = "0.4.0",
    what = I("Cleaning column names in `gcs_read_csv()`"),
    details = c(
      "i" = "ojoutils 0.5.0 moves the cleaning out of `gcs_read_csv()`.",
      "i" = "To keep clean names, pipe the result into `janitor::clean_names()`.",
      "i" = "To get the 0.5.0 behavior now, pass `clean_names = FALSE`."
    )
  )

  janitor::clean_names(csv_data)
}

#' Write a CSV file to Google Cloud Storage
#'
#' @description
#' Writes a data frame to a CSV file in Google Cloud Storage using the arrow
#' package. Optionally returns metadata about the uploaded object.
#'
#' @details
#' The data frame is serialized with [arrow::write_csv_arrow()] in memory and
#' uploaded with [gcs_upload_raw()]. No temporary file is written. The upload
#' method, its retries, and the generation precondition that `overwrite`
#' selects work as the Details of [gcs_upload_raw()] describe.
#'
#' When `meta = TRUE`, the function returns the metadata from the upload
#' response, including:
#' - The GCS path
#' - MD5 hash for integrity verification
#' - Generation number for versioning
#' - File size
#' - Last updated timestamp
#'
#' @inheritParams gcs_upload_raw
#' @param data A data frame to write to GCS.
#' @param bucket Character string. The name of the GCS bucket to write to.
#' @param object Character string. The destination path for the CSV file within
#'   the bucket (e.g., "folder/subfolder/filename.csv").
#' @param meta Logical. If `TRUE`, returns a list with object metadata. If `FALSE`
#'   (default), returns the GCS path invisibly.
#'
#' @return If `meta = TRUE`, a list containing:
#'   - `path`: The full GCS path to the object
#'   - `md5_hash`: The MD5 hash of the uploaded object
#'   - `generation`: The object's generation number
#'   - `size`: The object size in bytes
#'   - `updated`: The last update timestamp
#'
#'   If `meta = FALSE`, the GCS path (invisibly).
#'
#' @examples
#' \dontrun{
#' # Write a data frame to GCS
#' gcs_write_csv(mtcars, "my-project-data", "output/mtcars.csv")
#'
#' # Write and get metadata back
#' meta <- gcs_write_csv(mtcars, "my-project-data", "output/mtcars.csv", meta = TRUE)
#' print(meta$md5_hash)
#' }
#'
#' @seealso [arrow::write_csv_arrow()] for write options
#'
#' @importFrom arrow write_csv_arrow
#' @export
gcs_write_csv <- function(
  data,
  bucket,
  object,
  meta = FALSE,
  overwrite = TRUE,
  upload_type = c(
    "auto",
    "media",
    "resumable"
  ),
  token = gcs_token()
) {
  upload_type <- rlang::arg_match(upload_type)

  metadata_list <- arrow_to_raw(arrow::write_csv_arrow, data) |>
    gcs_upload_raw(
      bucket = bucket,
      object = object,
      content_type = "text/csv",
      overwrite = overwrite,
      upload_type = upload_type,
      token = token
    )

  if (meta) {
    return(metadata_list)
  }

  invisible(metadata_list$path)
}

# Excel ======================================================================

#' Read an Excel workbook from Google Cloud Storage
#'
#' @description
#' Reads one worksheet of an Excel workbook in GCS into a data frame. The
#' workbook is downloaded into memory and read from there, so no file is
#' written to disk.
#'
#' @details
#' The object is downloaded with [gcs_download_raw()], so the read needs memory
#' equal to the object size. Retry and error behavior match
#' [gcs_download_raw()]. The bytes are read with [fastexcel::read_excel()],
#' which needs the fastexcel package.
#'
#' Column names are kept as the worksheet stores them. To convert them to
#' snake_case, pipe the result to `janitor::clean_names()`.
#'
#' @inheritParams gcs_download_raw
#' @param bucket Character string. The name of the GCS bucket that holds the
#'   workbook.
#' @param object Character string. The name of the Excel object.
#' @param ... Additional arguments passed to [fastexcel::read_excel()], such as
#'   `sheet`. `file` and `as` are set by `gcs_read_excel()`.
#'
#' @return A tibble.
#'
#' @examples
#' \dontrun{
#' profile <- gcs_read_excel("my-project-data", "landing/profile.xlsx")
#'
#' # Read the worksheet named "Admissions"
#' admissions <- gcs_read_excel(
#'   "my-project-data",
#'   "landing/profile.xlsx",
#'   sheet = "Admissions"
#' )
#' }
#'
#' @export
gcs_read_excel <- function(
  bucket,
  object,
  token = gcs_token(),
  ...
) {
  rlang::check_installed("fastexcel", reason = "to read Excel workbooks.")

  gcs_download_raw(bucket, object, token = token) |>
    fastexcel::read_excel(..., as = "tibble")
}

# Datasets ===================================================================

#' Open objects in Google Cloud Storage as a lazy arrow dataset
#'
#' @description
#' Opens one GCS object, or every object under a prefix, as an arrow Dataset
#' with [arrow::open_dataset()]. dplyr verbs on the dataset build a query, and
#' [dplyr::collect()] runs it and returns a tibble.
#'
#' @details
#' The dataset reads through arrow's GCS filesystem, authenticated with
#' `token`, the same token as the other GCS helpers. Nothing is read until the
#' query runs. For Parquet files, arrow then reads only the columns that the
#' query uses.
#'
#' Lazy datasets need arrow built with GCS support
#' ([arrow::arrow_with_gcs()]). Without it, the function stops. To read one
#' object into memory instead, use [gcs_read_parquet()] or [gcs_read_csv()].
#'
#' @inheritParams gcs_download_raw
#' @param bucket Character string. The name of the GCS bucket.
#' @param object Character string. The name of one object, such as
#'   `"processed/profile.parquet"`, or a prefix that holds many
#'   objects, such as `"processed"`.
#' @param ... Additional arguments passed to [arrow::open_dataset()], such as
#'   `format = "csv"` (the default is `"parquet"`) or `partitioning`.
#'
#' @return An arrow `FileSystemDataset`.
#'
#' @examples
#' \dontrun{
#' library(dplyr)
#'
#' # Read the 2026 admissions from every Parquet file under the prefix
#' admissions <- gcs_open_dataset("my-project-data", "processed") |>
#'   filter(admit_date >= as.Date("2026-01-01")) |>
#'   select(doc_num, admit_date) |>
#'   collect()
#'
#' # Open CSV files instead of Parquet files
#' cases <- gcs_open_dataset("my-project-data", "raw/cases", format = "csv")
#' }
#'
#' @export
gcs_open_dataset <- function(bucket, object, token = gcs_token(), ...) {
  check_gcs_location(bucket, object)

  if (!arrow::arrow_with_gcs()) {
    cli::cli_abort(c(
      "Lazy datasets need arrow built with GCS support.",
      "i" = "{.code arrow::arrow_with_gcs()} returns {.code FALSE} in this session.",
      "i" = "To read one object into memory, use {.fn gcs_read_parquet} or {.fn gcs_read_csv}."
    ))
  }

  filesystem <- gcs_arrow_filesystem(token)

  paste0(bucket, "/", object) |>
    filesystem$path() |>
    arrow::open_dataset(...)
}

# Targets ====================================================================

tar_gcs_write <- function(name_string, data_expr, writer, bucket, object, ...) {
  cmd <- rlang::expr(
    (!!writer)(
      !!data_expr,
      bucket = !!bucket,
      object = !!object,
      meta = TRUE
    )
  )

  targets::tar_target_raw(
    name = name_string,
    command = cmd,
    format = "qs",
    ...
  )
}

#' Create a targets pipeline target for writing CSVs to GCS
#'
#' @description
#' Creates a targets pipeline target that writes a data frame to Google Cloud
#' Storage as a CSV file. This is a convenience wrapper around targets::tar_target()
#' specifically designed for GCS CSV outputs.
#'
#' @details
#' The target command calls `ojoutils::gcs_write_csv()` with `meta = TRUE` and
#' returns the metadata list as the target value. The command names the
#' package explicitly, so the pipeline does not need to attach ojoutils.
#'
#' The target is created with format = "qs" for efficient serialization of
#' the metadata list.
#'
#' The `data` parameter is captured as an expression and evaluated at build time,
#' allowing you to reference upstream targets or other R objects.
#'
#' @param name Symbol. The name of the target (unquoted).
#' @param data Expression. The data frame to write to GCS. Can reference upstream
#'   targets or other R objects.
#' @param bucket Character string. The name of the GCS bucket to write to.
#' @param object Character string. The destination path for the CSV file within
#'   the bucket.
#' @param ... Additional arguments passed to [targets::tar_target()].
#'
#' @return A targets target object suitable for use in a `_targets.R` file.
#'
#' @examples
#' \dontrun{
#' # In your _targets.R file:
#' library(targets)
#'
#' list(
#'   tar_target(clean_data, clean_my_data(raw_data)),
#'   ojoutils::tar_gcs_csv(
#'     gcs_output,
#'     clean_data,
#'     bucket = "my-project-data",
#'     object = "processed/clean_data.csv"
#'   )
#' )
#' }
#'
#' @seealso [targets::tar_target()] for general target options,
#'   [gcs_write_csv()] for the underlying write operation
#'
#' @importFrom rlang ensym as_name enexpr expr
#' @importFrom targets tar_target_raw
#' @export
tar_gcs_csv <- function(name, data, bucket, object, ...) {
  tar_gcs_write(
    name_string = rlang::ensym(name) |>
      rlang::as_name(),
    data_expr = rlang::enexpr(data),
    writer = quote(ojoutils::gcs_write_csv),
    bucket = bucket,
    object = object,
    ...
  )
}

#' Create a targets pipeline target for writing Parquet files to GCS
#'
#' @description
#' Creates a target that writes a data frame to Google Cloud Storage as a
#' Parquet file and stores the object metadata as the target value.
#'
#' @inherit tar_gcs_csv details
#' @inheritParams tar_gcs_csv
#' @param object Character string. The destination path for the Parquet file
#'   within the bucket.
#'
#' @return A targets target object suitable for use in a `_targets.R` file.
#'
#' @examples
#' \dontrun{
#' ojoutils::tar_gcs_parquet(
#'   profile_loaded,
#'   profile_processed,
#'   bucket = "my-project-data",
#'   object = "processed/profile.parquet"
#' )
#' }
#'
#' @seealso [gcs_write_parquet()] for the underlying write operation
#'
#' @export
tar_gcs_parquet <- function(name, data, bucket, object, ...) {
  tar_gcs_write(
    name_string = rlang::ensym(name) |>
      rlang::as_name(),
    data_expr = rlang::enexpr(data),
    writer = quote(ojoutils::gcs_write_parquet),
    bucket = bucket,
    object = object,
    ...
  )
}
