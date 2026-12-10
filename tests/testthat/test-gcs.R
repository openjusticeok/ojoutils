upload_response <- function(req, object = "dir/file.parquet") {
  body_size <- length(req$body$data) |>
    as.character()

  httr2::response_json(
    status_code = 200,
    body = list(
      name = object,
      md5Hash = "abc==",
      generation = "1700000000000000",
      size = body_size,
      updated = "2026-11-15T00:00:00.000Z"
    )
  )
}

# Returns a mock that records each request in `recorder$requests`.
recording_mock <- function(recorder, respond) {
  recorder$requests <- list()

  function(req) {
    recorder$requests <- c(
      recorder$requests,
      list(
        req
      )
    )
    respond(req)
  }
}

raw_response <- function(text) {
  body <- charToRaw(text)
  httr2::response(status_code = 200, body = body)
}

# The metadata read that an upload with `overwrite = TRUE` sends first.
is_metadata_read <- function(req) {
  startsWith(req$url, "https://storage.googleapis.com/storage/v1/b/")
}

not_found_response <- function() {
  httr2::response_json(
    status_code = 404,
    body = list(
      error = list(
        message = "No such object"
      )
    )
  )
}

# Answers the metadata read with 404, as for an object that does not exist
# yet, and passes every other request to `respond`.
answer_absent_object <- function(respond) {
  function(req) {
    if (is_metadata_read(req)) {
      absent_resp <- not_found_response()
      return(absent_resp)
    }

    respond(req)
  }
}

# A GCS stand-in that refuses one upload request with status 412 and answers
# metadata reads with a stored object whose MD5 hash is `stored_md5`, or with
# no MD5 hash, as for a composite object, when `stored_md5` is NULL.
# `refuse_at` is "media", "session" (the resumable session start), or
# "final_chunk".
refusing_gcs <- function(stored_md5, refuse_at) {
  stored_list <- list(
    generation = "1700000000000000",
    size = "1"
  )
  stored_list$md5Hash <- stored_md5
  session_headers_list <- list(
    Location = "https://session.example/upload/1"
  )

  function(req) {
    # Request URLs are never missing, so no condition below can be NA.
    request_kind <- dplyr::case_when(
      grepl("uploadType=media", req$url, fixed = TRUE) ~ "media",
      grepl("uploadType=resumable", req$url, fixed = TRUE) ~ "session",
      startsWith(req$url, "https://session.example/") ~ "final_chunk",
      .default = "metadata"
    )

    if (request_kind == refuse_at) {
      refused_resp <- httr2::response_json(
        status_code = 412,
        body = list(
          error = list(
            message = "At least one of the pre-conditions you specified did not hold."
          )
        )
      )
      return(refused_resp)
    }

    if (request_kind == "session") {
      session_resp <- httr2::response(
        status_code = 200,
        headers = session_headers_list
      )
      return(session_resp)
    }

    httr2::response_json(body = stored_list)
  }
}

# Uploads `body` to refusing_gcs(), with a media upload when `refuse_at` is
# "media" and a resumable upload otherwise.
upload_to_refusing_gcs <- function(body, stored_md5, refuse_at, overwrite) {
  upload_type <- if (refuse_at == "media") {
    "media"
  } else {
    "resumable"
  }

  httr2::with_mocked_responses(
    refusing_gcs(stored_md5, refuse_at),
    gcs_upload_raw(
      body,
      "b",
      "o",
      overwrite = overwrite,
      upload_type = upload_type,
      token = "t"
    )
  )
}

# httr2::with_mocked_responses() answers before httr2's retry loop runs, so
# retry tests replace curl::curl_fetch_memory(), which the loop calls for each
# attempt. Each entry of `outcomes` is a status code to answer with, or
# "drop" for a connection that fails before any response. Requests to URLs
# that match `metadata_pattern` answer with `metadata_status` and do not use
# up an outcome. Every request URL is recorded in `recorder$urls`.
local_curl_outcomes <- function(
  recorder,
  outcomes,
  metadata_pattern = "^$",
  metadata_status = 404,
  env = parent.frame()
) {
  recorder$urls <- character()
  recorder$outcome_count <- 0

  local_mocked_bindings(
    sys_sleep = function(seconds, task, ...) invisible(),
    .package = "httr2",
    .env = env
  )
  local_mocked_bindings(
    curl_fetch_memory = function(url, handle) {
      recorder$urls <- c(
        recorder$urls,
        url
      )

      if (grepl(metadata_pattern, url)) {
        metadata_resp <- fake_curl_response(url, metadata_status)
        return(metadata_resp)
      }

      recorder$outcome_count <- recorder$outcome_count + 1
      outcome <- outcomes[[recorder$outcome_count]]

      if (identical(outcome, "drop")) {
        stop("Recv failure: Connection reset by peer")
      }

      fake_curl_response(url, outcome)
    },
    .package = "curl",
    .env = env
  )
}

# The list that curl::curl_fetch_memory() returns, with a JSON object resource.
fake_curl_response <- function(url, status) {
  headers_text <- paste0(
    "HTTP/1.1 ",
    status,
    "\r\nContent-Type: application/json\r\n\r\n"
  )
  body_text <- '{"md5Hash": "abc==", "generation": "1700000000000000", "size": "1"}'

  list(
    url = url,
    status_code = status,
    type = "application/json",
    headers = charToRaw(headers_text),
    modified = NA,
    times = c(
      total = 0
    ),
    content = charToRaw(body_text),
    method = "POST"
  )
}

test_that("gcs_auth_bucket still signs in googleCloudStorageR and warns that it is deprecated", {
  withr::local_options(lifecycle_verbosity = "warning")
  recorder <- new.env()
  local_mocked_bindings(gcs_token = function(scopes) "test-token")
  local_mocked_bindings(
    gcs_auth = function(token) {
      recorder$token <- token
    },
    gcs_global_bucket = function(bucket) {
      recorder$bucket <- bucket
    },
    .package = "googleCloudStorageR"
  )

  expect_warning(
    bucket <- gcs_auth_bucket("my-bucket"),
    "gcs_global_bucket",
    class = "lifecycle_warning_deprecated"
  )

  expect_equal(bucket, "my-bucket")
  expect_equal(recorder$token, "test-token")
  expect_equal(recorder$bucket, "my-bucket")
})

test_that("gcs_upload_raw sends a media upload with bearer auth and returns metadata", {
  recorder <- new.env()
  body <- charToRaw("hello")
  mock <- recording_mock(
    recorder,
    function(req) upload_response(req, "dir/a b.txt")
  )

  metadata_list <- httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(
      body,
      bucket = "my-bucket",
      object = "dir/a b.txt",
      content_type = "text/plain",
      token = "test-token"
    )
  )

  metadata_request <- recorder$requests[[1]]
  request <- recorder$requests[[2]]
  request_headers <- httr2::req_get_headers(request, redacted = "reveal")

  expect_length(recorder$requests, 2)
  expect_equal(
    metadata_request$url,
    "https://storage.googleapis.com/storage/v1/b/my-bucket/o/dir%2Fa%20b.txt"
  )
  expect_match(request$url, "^https://storage.googleapis.com/upload/storage/v1/b/my-bucket/o\\?")
  expect_match(request$url, "uploadType=media")
  expect_match(request$url, "name=dir%2Fa%20b.txt")
  expect_match(request$url, "ifGenerationMatch=1700000000000000")
  expect_equal(request_headers$Authorization, "Bearer test-token")
  # The MD5 hash of "hello", computed outside R.
  expect_equal(request_headers$`X-Goog-Hash`, "md5=XUFAKrxLKna5cZ2REBfFkg==")
  expect_equal(request$body$data, body)
  expect_equal(request$body$content_type, "text/plain")
  expect_equal(metadata_list$path, "gs://my-bucket/dir/a b.txt")
  expect_equal(metadata_list$size, "5")
  expect_equal(metadata_list$generation, "1700000000000000")
})

test_that("gcs_upload_raw with overwrite = FALSE requires the object to be absent", {
  recorder <- new.env()
  body <- charToRaw("x")
  mock <- recording_mock(recorder, upload_response)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", overwrite = FALSE, token = "t")
  )

  expect_length(recorder$requests, 1)
  expect_match(recorder$requests[[1]]$url, "ifGenerationMatch=0")
})

test_that("gcs_upload_raw with overwrite = TRUE sends 0 when the object does not exist", {
  recorder <- new.env()
  body <- charToRaw("x")
  absent_mock <- answer_absent_object(upload_response)
  mock <- recording_mock(recorder, absent_mock)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", overwrite = TRUE, token = "t")
  )

  expect_length(recorder$requests, 2)
  expect_match(recorder$requests[[2]]$url, "ifGenerationMatch=0")
})

test_that("gcs_upload_raw uploads without a precondition when the account cannot read objects", {
  recorder <- new.env()
  body <- charToRaw("x")
  forbidden_mock <- function(req) {
    if (is_metadata_read(req)) {
      forbidden_resp <- httr2::response_json(
        status_code = 403,
        body = list(
          error = list(
            message = "caller lacks storage.objects.get"
          )
        )
      )
      return(forbidden_resp)
    }

    upload_response(req)
  }
  mock <- recording_mock(recorder, forbidden_mock)
  upload_without_read <- function() {
    httr2::with_mocked_responses(
      mock,
      gcs_upload_raw(
        body,
        "creator-only-bucket",
        "o",
        overwrite = TRUE,
        token = "t"
      )
    )
  }

  expect_message(
    metadata_list <- upload_without_read(),
    "storage.objects.get"
  )
  expect_no_message(
    upload_without_read()
  )

  upload_urls <- recorder$requests |>
    purrr::discard(is_metadata_read) |>
    purrr::map_chr("url")

  expect_length(recorder$requests, 4)
  expect_length(upload_urls, 2)
  expect_match(upload_urls, "uploadType=media")
  expect_no_match(upload_urls, "ifGenerationMatch")
  expect_equal(metadata_list$generation, "1700000000000000")
})

test_that("gcs_upload_raw stops when the metadata read fails with a status other than 403 or 404", {
  recorder <- new.env()
  body <- charToRaw("x")
  unauthorized_mock <- function(req) {
    httr2::response_json(
      status_code = 401,
      body = list(
        error = list(
          message = "Invalid Credentials"
        )
      )
    )
  }
  mock <- recording_mock(recorder, unauthorized_mock)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", overwrite = TRUE, token = "t")
  ) |>
    expect_error("Invalid Credentials")
  expect_length(recorder$requests, 1)
})

test_that("a refused upload returns the stored object when GCS holds the same bytes", {
  body <- charToRaw("x")
  body_md5 <- openssl::md5(body) |>
    openssl::base64_encode()

  media_false_list <- upload_to_refusing_gcs(
    body,
    body_md5,
    "media",
    overwrite = FALSE
  )
  media_true_list <- upload_to_refusing_gcs(
    body,
    body_md5,
    "media",
    overwrite = TRUE
  )
  session_list <- upload_to_refusing_gcs(
    body,
    body_md5,
    "session",
    overwrite = FALSE
  )
  final_chunk_list <- upload_to_refusing_gcs(
    body,
    body_md5,
    "final_chunk",
    overwrite = TRUE
  )

  expect_equal(media_false_list$md5_hash, body_md5)
  expect_equal(media_true_list$md5_hash, body_md5)
  expect_equal(session_list$md5_hash, body_md5)
  expect_equal(final_chunk_list$md5_hash, body_md5)
})

test_that("a refused upload with different bytes stops with a message for each overwrite setting", {
  body <- charToRaw("x")

  upload_to_refusing_gcs(body, "other==", "media", overwrite = FALSE) |>
    expect_error("with different content")
  upload_to_refusing_gcs(body, "other==", "media", overwrite = FALSE) |>
    expect_error("overwrite = TRUE")
  upload_to_refusing_gcs(body, "other==", "media", overwrite = TRUE) |>
    expect_error("Another writer changed")
  upload_to_refusing_gcs(body, "other==", "media", overwrite = TRUE) |>
    expect_error("Run the upload again")
  upload_to_refusing_gcs(body, "other==", "session", overwrite = FALSE) |>
    expect_error("with different content")
  upload_to_refusing_gcs(body, "other==", "final_chunk", overwrite = TRUE) |>
    expect_error("Another writer changed")
})

test_that("a refused upload of a composite object says that it cannot compare the bytes", {
  body <- charToRaw("x")

  upload_to_refusing_gcs(body, NULL, "media", overwrite = FALSE) |>
    expect_error("composite object without an MD5 hash")
  upload_to_refusing_gcs(body, NULL, "final_chunk", overwrite = TRUE) |>
    expect_error("composite object without an MD5 hash")
})

test_that("gcs requests report the GCS error message and do not retry 403", {
  recorder <- new.env()
  mock <- recording_mock(
    recorder,
    function(req) {
      httr2::response_json(
        status_code = 403,
        body = list(
          error = list(
            message = "caller lacks storage.objects.get"
          )
        )
      )
    }
  )

  expect_error(
    httr2::with_mocked_responses(
      mock,
      gcs_download_raw("b", "o", token = "t")
    ),
    "caller lacks storage.objects.get"
  )
  expect_length(recorder$requests, 1)
})

test_that("gcs requests retry only transient statuses", {
  # Mocked responses bypass httr2's retry loop, so test the retry policy.
  request <- gcs_request("https://example.com", token = "t")
  is_transient <- request$policies$retry_is_transient
  status_503 <- httr2::response(status_code = 503)
  status_429 <- httr2::response(status_code = 429)
  status_403 <- httr2::response(status_code = 403)
  status_404 <- httr2::response(status_code = 404)

  expect_equal(request$policies$retry_max_tries, 5)
  is_transient(status_503) |>
    expect_true()
  is_transient(status_429) |>
    expect_true()
  is_transient(status_403) |>
    expect_false()
  is_transient(status_404) |>
    expect_false()
  httr2::response(status_code = 501) |>
    is_transient() |>
    expect_false()
  expect_true(request$policies$retry_on_failure)
})

test_that("a media upload retries a transient status and a dropped connection", {
  recorder <- new.env()
  body <- charToRaw("x")
  transient_outcome_list <- list(
    503,
    200
  )
  local_curl_outcomes(
    recorder,
    transient_outcome_list,
    metadata_pattern = "^https://storage.googleapis.com/storage/v1/b/"
  )

  metadata_list <- gcs_upload_raw(body, "b", "o", token = "t")
  upload_urls <- recorder$urls[-1]

  expect_length(upload_urls, 2)
  expect_match(upload_urls, "ifGenerationMatch=0")
  expect_equal(metadata_list$generation, "1700000000000000")

  dropped_outcome_list <- list(
    "drop",
    200
  )
  local_curl_outcomes(
    recorder,
    dropped_outcome_list,
    metadata_pattern = "^https://storage.googleapis.com/storage/v1/b/"
  )

  metadata_list <- gcs_upload_raw(body, "b", "o", token = "t")
  upload_urls <- recorder$urls[-1]

  expect_length(upload_urls, 2)
  expect_match(upload_urls, "ifGenerationMatch=0")
  expect_equal(metadata_list$generation, "1700000000000000")
})

test_that("an upload that GCS rejects for its MD5 hash stops without a retry", {
  recorder <- new.env()
  body <- charToRaw("hello")
  rejecting_mock <- function(error_message) {
    rejecting_respond <- function(req) {
      httr2::response_json(
        status_code = 400,
        body = list(
          error = list(
            message = error_message
          )
        )
      )
    }
    absent_respond <- answer_absent_object(rejecting_respond)
    recording_mock(recorder, absent_respond)
  }
  md5_message <- paste(
    "Provided MD5 hash \"XUFAKrxLKna5cZ2REBfFkg==\" doesn't match",
    "calculated MD5 hash \"1B2M2Y8AsgTpgAmY7PhCfg==\"."
  )

  httr2::with_mocked_responses(
    rejecting_mock(md5_message),
    gcs_upload_raw(body, "b", "o", token = "t")
  ) |>
    expect_error("do not match their MD5 hash")
  # The metadata read, then one upload request.
  expect_length(recorder$requests, 2)
  other_error <- httr2::with_mocked_responses(
    rejecting_mock("Invalid argument."),
    gcs_upload_raw(body, "b", "o", token = "t")
  ) |>
    rlang::catch_cnd(classes = "error")

  # The error that GCS returned, not an ojoutils error wrapped around it.
  expect_s3_class(other_error, "httr2_http_400")
  conditionMessage(other_error) |>
    expect_no_match("MD5")
})

# A download response for `body_text` with `hash_headers`, a character vector
# of `x-goog-hash` and related header lines.
hashed_download <- function(body_text, hash_headers) {
  body <- charToRaw(body_text)

  httr2::with_mocked_responses(
    function(req) {
      httr2::response(
        status_code = 200,
        headers = hash_headers,
        body = body
      )
    },
    gcs_download_raw("b", "o", token = "t")
  )
}

test_that("gcs_download_raw checks the MD5 hash that GCS sends", {
  # Hashes of "123456789", computed outside R.
  matching_headers <- c(
    "x-goog-hash: crc32c=4waSgw==,md5=JfnnlDI7RTiF9RgfG2JNCw=="
  )
  wrong_md5_headers <- c(
    "x-goog-hash: crc32c=4waSgw==",
    "x-goog-hash: md5=XUFAKrxLKna5cZ2REBfFkg=="
  )
  expected_bytes <- charToRaw("123456789")

  hashed_download("123456789", matching_headers) |>
    expect_identical(expected_bytes)
  hashed_download("123456789", wrong_md5_headers) |>
    expect_error("do not match the MD5 hash")
})

test_that("gcs_download_raw checks the CRC32C checksum when GCS sends no MD5 hash", {
  # The CRC32C check value of "123456789" is e3069283, 4waSgw== in base64.
  composite_headers <- c(
    "x-goog-hash: crc32c=4waSgw=="
  )
  expected_bytes <- charToRaw("123456789")

  hashed_download("123456789", composite_headers) |>
    expect_identical(expected_bytes)
  hashed_download("123456780", composite_headers) |>
    expect_error("do not match the CRC32C checksum")
})

test_that("gcs_download_raw skips the check for an object stored with gzip encoding", {
  gzip_headers <- c(
    "x-goog-stored-content-encoding: gzip",
    "x-goog-hash: md5=XUFAKrxLKna5cZ2REBfFkg=="
  )
  expected_bytes <- charToRaw("123456789")

  hashed_download("123456789", gzip_headers) |>
    expect_identical(expected_bytes)
})

test_that("gcs_download_raw returns an empty raw vector for a zero-byte object", {
  bytes <- httr2::with_mocked_responses(
    function(req) httr2::response(status_code = 200),
    gcs_download_raw("b", "empty.txt", token = "t")
  )

  empty_bytes <- raw()

  expect_identical(bytes, empty_bytes)
})

test_that("gcs_download_raw escapes the object name in the path", {
  recorder <- new.env()
  mock <- recording_mock(
    recorder,
    function(req) raw_response("x")
  )

  httr2::with_mocked_responses(
    mock,
    gcs_download_raw("b", "landing/batch 1/Profile.xlsx", token = "t")
  )

  expect_equal(
    recorder$requests[[1]]$url,
    "https://storage.googleapis.com/storage/v1/b/b/o/landing%2Fbatch%201%2FProfile.xlsx?alt=media"
  )
})

test_that("gcs_list_objects follows nextPageToken across pages", {
  recorder <- new.env()
  first_page_list <- list(
    items = list(
      list(
        name = "p/a"
      ),
      list(
        name = "p/b"
      )
    ),
    nextPageToken = "next-1"
  )
  last_page_list <- list(
    items = list(
      list(
        name = "p/c"
      )
    )
  )
  mock <- recording_mock(
    recorder,
    function(req) {
      page_list <- if (grepl("pageToken", req$url)) {
        last_page_list
      } else {
        first_page_list
      }
      httr2::response_json(body = page_list)
    }
  )

  objects <- httr2::with_mocked_responses(
    mock,
    gcs_list_objects("b", prefix = "p/", token = "t")
  )

  urls <- recorder$requests |>
    purrr::map_chr("url")

  expect_equal(
    objects,
    c(
      "p/a",
      "p/b",
      "p/c"
    )
  )
  expect_length(urls, 2)
  expect_match(urls[[1]], "prefix=p%2F")
  expect_match(urls[[2]], "pageToken=next-1")
})

test_that("gcs_list_objects returns an empty character vector when nothing matches", {
  empty_page_list <- list(
    kind = "storage#objects"
  )
  no_objects <- character()

  objects <- httr2::with_mocked_responses(
    function(req) httr2::response_json(body = empty_page_list),
    gcs_list_objects("b", prefix = "missing/", token = "t")
  )

  expect_identical(objects, no_objects)
})

test_that("gcs_write_parquet and gcs_read_parquet round-trip a data frame", {
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")
  recorder <- new.env()
  admit_dates <- c(
    "2024-01-02",
    NA
  ) |>
    as.Date()
  profile_data <- tibble::tibble(
    doc_num = c(
      "00012345",
      "00067890"
    ),
    admit_date = admit_dates,
    n = 1:2
  )
  mock <- recording_mock(recorder, upload_response)

  path <- httr2::with_mocked_responses(
    mock,
    gcs_write_parquet(profile_data, "b", "dir/file.parquet", token = "t")
  )
  stored <- recorder$requests[[2]]$body$data

  result_data <- httr2::with_mocked_responses(
    function(req) httr2::response(status_code = 200, body = stored),
    gcs_read_parquet("b", "dir/file.parquet", token = "t")
  )

  expect_equal(path, "gs://b/dir/file.parquet")
  expect_equal(result_data, profile_data, ignore_attr = TRUE)
})

test_that("gcs_write_csv and gcs_read_csv round-trip through the same transfer path", {
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")
  recorder <- new.env()
  input_data <- tibble::tibble(`Doc Num` = 1:2)
  mock <- recording_mock(
    recorder,
    function(req) upload_response(req, "dir/file.csv")
  )

  metadata_list <- httr2::with_mocked_responses(
    mock,
    gcs_write_csv(input_data, "b", "dir/file.csv", meta = TRUE, token = "t")
  )
  stored <- recorder$requests[[2]]$body$data

  result_data <- httr2::with_mocked_responses(
    function(req) httr2::response(status_code = 200, body = stored),
    gcs_read_csv("b", "dir/file.csv", clean_names = FALSE, token = "t")
  )

  expect_equal(recorder$requests[[2]]$body$content_type, "text/csv")
  expect_equal(metadata_list$path, "gs://b/dir/file.csv")
  expect_named(result_data, "Doc Num")
  expect_equal(result_data$`Doc Num`, 1:2)
})

test_that("gcs_read_csv cleans names with a deprecation warning unless clean_names = FALSE", {
  withr::local_options(lifecycle_verbosity = "warning")
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")
  csv_text <- "Doc Num,Admit Date\n00012345,2026-01-02\n"
  read_csv_text <- function(...) {
    httr2::with_mocked_responses(
      function(req) raw_response(csv_text),
      gcs_read_csv("b", "o.csv", token = "t", ...)
    )
  }
  clean_columns <- c(
    "doc_num",
    "admit_date"
  )
  stored_columns <- c(
    "Doc Num",
    "Admit Date"
  )

  expect_warning(
    default_data <- read_csv_text(),
    class = "lifecycle_warning_deprecated"
  )
  expect_warning(
    true_data <- read_csv_text(clean_names = TRUE),
    "janitor::clean_names",
    class = "lifecycle_warning_deprecated"
  )
  expect_no_warning(
    false_data <- read_csv_text(clean_names = FALSE)
  )

  expect_named(default_data, clean_columns)
  expect_named(true_data, clean_columns)
  expect_named(false_data, stored_columns)
})

test_that("gcs_read_csv passes ... to arrow::read_csv_arrow()", {
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")
  csv_text <- "case_id,county,filed\nCF-1,tulsa,2026-01-02\nCF-2,creek,2026-02-03\n"
  kept_columns <- c(
    "case_id",
    "filed"
  )
  case_ids <- c(
    "CF-1",
    "CF-2"
  )

  result_data <- httr2::with_mocked_responses(
    function(req) raw_response(csv_text),
    gcs_read_csv(
      "b",
      "cases.csv",
      clean_names = FALSE,
      token = "t",
      col_select = dplyr::all_of(kept_columns)
    )
  )

  expect_named(result_data, kept_columns)
  expect_equal(result_data$case_id, case_ids)
})

# A local folder that stands in for a bucket: `bucket_folder/b/dir` holds
# `file.parquet` with columns `x` and `y`.
local_bucket_folder <- function(env = parent.frame()) {
  bucket_folder <- withr::local_tempdir(.local_envir = env)
  parquet_path <- fs::path(bucket_folder, "b", "dir", "file.parquet")
  fs::path_dir(parquet_path) |>
    fs::dir_create()
  data.frame(x = 1:3, y = letters[1:3]) |>
    arrow::write_parquet(parquet_path)

  bucket_folder
}

test_that("reads stream through arrow's GCS filesystem with the helpers' token", {
  local_mocked_bindings(arrow_with_gcs = function() TRUE, .package = "arrow")
  recorder <- new.env()
  bucket_folder <- local_bucket_folder()
  local_mocked_bindings(
    gcs_arrow_filesystem = function(token) {
      recorder$token <- token
      arrow::SubTreeFileSystem$create(bucket_folder)
    }
  )

  result_data <- gcs_read_parquet("b", "dir/file.parquet", token = "t")

  expect_equal(recorder$token, "t")
  expect_equal(result_data$x, 1:3)
})

test_that("gcs_read_parquet passes ... to arrow::read_parquet()", {
  local_mocked_bindings(arrow_with_gcs = function() TRUE, .package = "arrow")
  bucket_folder <- local_bucket_folder()
  local_mocked_bindings(
    gcs_arrow_filesystem = function(token) {
      arrow::SubTreeFileSystem$create(bucket_folder)
    }
  )

  result_data <- gcs_read_parquet(
    "b",
    "dir/file.parquet",
    token = "t",
    col_select = x,
    as_data_frame = FALSE
  )

  expect_s3_class(result_data, "Table")
  expect_named(result_data, "x")
})

test_that("gcs_open_dataset opens a prefix as a lazy dataset with the helpers' token", {
  local_mocked_bindings(arrow_with_gcs = function() TRUE, .package = "arrow")
  recorder <- new.env()
  bucket_folder <- local_bucket_folder()
  second_path <- fs::path(bucket_folder, "b", "dir", "file-2.parquet")
  data.frame(x = 4:5, y = letters[4:5]) |>
    arrow::write_parquet(second_path)
  local_mocked_bindings(
    gcs_arrow_filesystem = function(token) {
      recorder$token <- token
      arrow::SubTreeFileSystem$create(bucket_folder)
    }
  )
  expected_x <- c(
    3L,
    4L,
    5L
  )

  lazy_data <- gcs_open_dataset("b", "dir", token = "t")
  result_data <- lazy_data |>
    dplyr::filter(x >= 3) |>
    dplyr::collect()

  expect_s3_class(lazy_data, "FileSystemDataset")
  expect_equal(recorder$token, "t")
  result_data$x |>
    sort() |>
    expect_equal(expected_x)
})

test_that("gcs_open_dataset passes ... to arrow::open_dataset()", {
  local_mocked_bindings(arrow_with_gcs = function() TRUE, .package = "arrow")
  bucket_folder <- withr::local_tempdir()
  csv_path <- fs::path(bucket_folder, "b", "raw", "cases.csv")
  fs::path_dir(csv_path) |>
    fs::dir_create()
  csv_path |>
    writeLines(
      text = c(
        "case_id,county",
        "CF-1,tulsa"
      )
    )
  local_mocked_bindings(
    gcs_arrow_filesystem = function(token) {
      arrow::SubTreeFileSystem$create(bucket_folder)
    }
  )

  result_data <- gcs_open_dataset("b", "raw", token = "t", format = "csv") |>
    dplyr::collect()

  expect_equal(result_data$case_id, "CF-1")
})

test_that("gcs_open_dataset stops without arrow's GCS support before it reads the token", {
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")
  # Forcing this promise stops with "the token was read". delayedAssign()
  # needs the unevaluated stop() call as its argument, so it cannot be piped.
  delayedAssign("unread_token", stop("the token was read")) # nolint: inline_nested_calls_linter.

  gcs_open_dataset("b", "dir", token = unread_token) |>
    expect_error("arrow built with GCS support")
})

test_that("gcs_read_excel reads the downloaded bytes and keeps the stored names", {
  skip_if_not_installed("fastexcel")
  recorder <- new.env()
  workbook_path <- system.file(
    "extdata/Pop_Density.xlsx",
    package = "fastexcel"
  )
  workbook_bytes <- readBin(workbook_path, "raw", file.size(workbook_path))
  local_mocked_bindings(
    gcs_download_raw = function(bucket, object, token) {
      recorder$args <- list(bucket = bucket, object = object, token = token)
      workbook_bytes
    }
  )

  result_data <- gcs_read_excel("b", "dir/file.xlsx", token = "t", n_max = 2)

  expect_equal(
    recorder$args,
    list(bucket = "b", object = "dir/file.xlsx", token = "t")
  )
  expect_s3_class(result_data, "tbl_df")
  expect_equal(nrow(result_data), 2)
  expect_true("Year" %in% names(result_data))
})

test_that("gcs helpers validate their inputs before any request", {
  prefixes <- c(
    "a",
    "b"
  )

  empty_bytes <- raw()

  gcs_download_raw("", "o", token = "t") |>
    expect_error("bucket")
  gcs_download_raw("b", NA_character_, token = "t") |>
    expect_error("object")
  gcs_upload_raw("not raw", "b", "o", token = "t") |>
    expect_error("raw vector")
  gcs_upload_raw(empty_bytes, "b", "o", overwrite = NA, token = "t") |>
    expect_error("overwrite")
  parquet_raw(1:3) |>
    expect_error("data frame")
  gcs_list_objects("b", prefix = prefixes, token = "t") |>
    expect_error("prefix")
})

test_that("gcs_access_token rejects a token without an access token", {
  token_list <- list(
    credentials = list(
      access_token = "xyz"
    )
  )
  empty_token_list <- list(
    credentials = list()
  )

  gcs_access_token("abc") |>
    expect_equal("abc")
  gcs_access_token(token_list) |>
    expect_equal("xyz")
  gcs_access_token(empty_token_list) |>
    expect_error("no access token")
})

test_that("tar_gcs_parquet builds a namespaced write command", {
  target <- tar_gcs_parquet(
    loaded_profile,
    profile_data,
    bucket = "my-project-data",
    object = "processed/x/profile.parquet"
  )

  command <- target$command$expr[[1]] |>
    deparse() |>
    paste(collapse = "")

  expect_equal(target$settings$name, "loaded_profile")
  expect_equal(target$settings$format, "qs")
  expect_match(command, "ojoutils::gcs_write_parquet\\(profile_data")
  expect_match(command, "meta = TRUE")
})

test_that("tar_gcs_csv builds a namespaced write command", {
  target <- tar_gcs_csv(loaded_csv, x, bucket = "b", object = "o.csv")

  command <- target$command$expr[[1]] |>
    deparse() |>
    paste(collapse = "")

  expect_match(command, "ojoutils::gcs_write_csv\\(x")
})

# A fake resumable session that stores bytes like GCS does. It answers the
# metadata read with 404, as for a new object. `fail_at` lists chunk requests
# (by number) that return 503 before storing anything, and `partial` stores
# only this many bytes of each chunk when set.
fake_resumable_session <- function(recorder, total_size, fail_at = integer(), partial = NULL) {
  recorder$requests <- list()
  recorder$stored <- raw()
  recorder$chunk_number <- 0
  session_headers_list <- list(
    Location = "https://session.example/upload/1"
  )

  function(req) {
    recorder$requests <- c(
      recorder$requests,
      list(
        req
      )
    )

    if (is_metadata_read(req)) {
      absent_resp <- not_found_response()
      return(absent_resp)
    }

    if (grepl("uploadType=resumable", req$url)) {
      session_resp <- httr2::response(status_code = 200, headers = session_headers_list)
      return(session_resp)
    }

    if (grepl("uploadType=media", req$url)) {
      media_resp <- upload_response(req)
      return(media_resp)
    }

    respond_to_session_chunk(recorder, req, total_size, fail_at, partial)
  }
}

respond_to_session_chunk <- function(recorder, req, total_size, fail_at, partial) {
  headers_list <- httr2::req_get_headers(req, redacted = "reveal")
  is_status_query <- startsWith(headers_list[["Content-Range"]], "bytes */")

  if (!is_status_query) {
    recorder$chunk_number <- recorder$chunk_number + 1

    if (recorder$chunk_number %in% fail_at) {
      failed_resp <- httr2::response(status_code = 503)
      return(failed_resp)
    }

    body <- req$body$data
    body_size <- length(body)
    keep_count <- if (is.null(partial)) {
      body_size
    } else {
      min(partial, body_size)
    }
    recorder$stored <- c(
      recorder$stored,
      body[seq_len(keep_count)]
    )
  }

  stored_count <- length(recorder$stored)

  if (stored_count >= total_size) {
    final_resp <- upload_response(req)
    return(final_resp)
  }

  range_headers_list <- if (stored_count == 0) {
    list()
  } else {
    list(
      Range = paste0("bytes=0-", stored_count - 1)
    )
  }

  httr2::response(status_code = 308, headers = range_headers_list)
}

repeat_bytes <- function(values, size) {
  rep_len(values, size) |>
    as.raw()
}

test_that("a resumable upload sends 256 KiB-aligned chunks and returns the object", {
  recorder <- new.env()
  chunk_size <- 256 * 1024
  body <- repeat_bytes(0:255, chunk_size * 2 + 1000)
  body_size <- length(body)
  mock <- fake_resumable_session(recorder, body_size)

  metadata_list <- httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "big.bin", upload_type = "resumable", chunk_size = chunk_size, token = "t")
  )

  content_ranges <- recorder$requests[-(1:2)] |>
    purrr::map_chr(function(req) httr2::req_get_headers(req, redacted = "reveal")[["Content-Range"]])
  expected_ranges <- c(
    "bytes 0-262143/525288",
    "bytes 262144-524287/525288",
    "bytes 524288-525287/525288"
  )

  hash_header_list <- recorder$requests[-(1:2)] |>
    purrr::map(function(req) {
      httr2::req_get_headers(req, redacted = "reveal")[["X-Goog-Hash"]]
    })
  body_hash <- openssl::md5(body) |>
    openssl::base64_encode()
  expected_header <- paste0("md5=", body_hash)

  expect_match(recorder$requests[[2]]$url, "uploadType=resumable")
  expect_equal(content_ranges, expected_ranges)
  # Only the final chunk carries the MD5 hash of the whole object.
  expect_null(hash_header_list[[1]])
  expect_null(hash_header_list[[2]])
  expect_equal(hash_header_list[[3]], expected_header)
  expect_identical(recorder$stored, body)
  expect_equal(metadata_list$path, "gs://b/big.bin")
})

test_that("a resumable upload resumes after a transient chunk failure", {
  local_mocked_bindings(gcs_sleep = function(seconds) NULL)
  recorder <- new.env()
  chunk_size <- 256 * 1024
  body <- repeat_bytes(1:200, chunk_size * 2)
  body_size <- length(body)
  mock <- fake_resumable_session(recorder, body_size, fail_at = 2)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", upload_type = "resumable", chunk_size = chunk_size, token = "t")
  )

  expect_identical(recorder$stored, body)
})

test_that("a resumable upload resends the bytes GCS did not store", {
  recorder <- new.env()
  chunk_size <- 256 * 1024
  body <- repeat_bytes(7:99, chunk_size * 2)
  body_size <- length(body)
  mock <- fake_resumable_session(recorder, body_size, partial = 100000)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", upload_type = "resumable", chunk_size = chunk_size, token = "t")
  )

  expect_identical(recorder$stored, body)
})

test_that("a resumable upload waits a random, growing time before each retry and stops after max_tries", {
  recorder <- new.env()
  recorder$waits <- numeric()
  local_mocked_bindings(
    gcs_sleep = function(seconds) {
      recorder$waits <- c(
        recorder$waits,
        seconds
      )
    }
  )
  chunk_size <- 256 * 1024
  body <- repeat_bytes(1:10, chunk_size)
  body_size <- length(body)
  mock <- fake_resumable_session(recorder, body_size, fail_at = 1:10)
  withr::local_seed(20261210)

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", upload_type = "resumable", chunk_size = chunk_size, max_tries = 3, token = "t")
  ) |>
    expect_error("failed 3 times at byte 0")
  # 3 attempts wait twice: 1 to 2 seconds, then 1 to 4 seconds.
  expect_length(recorder$waits, 2)
  expect_true(recorder$waits[[1]] >= 1 && recorder$waits[[1]] <= 2)
  expect_true(recorder$waits[[2]] >= 1 && recorder$waits[[2]] <= 4)
})

test_that("the chunk backoff draws from 1 to 2^attempt seconds and never waits more than 60", {
  withr::local_seed(20261210)
  attempts <- rep(1:8, each = 50)
  ceilings <- pmin(2^attempts, 60)

  waits <- attempts |>
    purrr::map_dbl(gcs_backoff_seconds)
  third_attempt_waits <- waits[attempts == 3]

  all(waits >= 1) |>
    expect_true()
  all(waits <= ceilings) |>
    expect_true()
  max(waits) |>
    expect_lte(60)
  # Jitter: the 50 waits after the third attempt are not all the same.
  unique(third_attempt_waits) |>
    length() |>
    expect_gt(1)
})

test_that("a resumable upload retries when a status check loses its connection", {
  local_mocked_bindings(gcs_sleep = function(seconds) NULL)
  recorder <- new.env()
  recorder$status_checks <- 0
  chunk_size <- 256 * 1024
  body <- repeat_bytes(1:50, chunk_size)
  session_mock <- fake_resumable_session(recorder, length(body), fail_at = 1)
  mock <- function(req) {
    headers_list <- httr2::req_get_headers(req, redacted = "reveal")
    content_range <- headers_list[["Content-Range"]]
    is_status_check <- !is.null(content_range) &&
      startsWith(content_range, "bytes */")

    if (is_status_check && recorder$status_checks == 0) {
      recorder$status_checks <- 1
      rlang::abort("Connection reset", class = "httr2_failure")
    }

    session_mock(req)
  }

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(
      body,
      "b",
      "o",
      upload_type = "resumable",
      chunk_size = chunk_size,
      token = "t"
    )
  )

  expect_identical(recorder$stored, body)
})

test_that("a resumable upload of an empty object finishes with one request", {
  recorder <- new.env()
  empty_bytes <- raw()
  mock <- fake_resumable_session(recorder, 0)

  metadata_list <- httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(empty_bytes, "b", "empty.txt", upload_type = "resumable", token = "t")
  )

  session_requests <- recorder$requests |>
    purrr::keep(function(req) startsWith(req$url, "https://session.example/"))

  expect_length(recorder$requests, 3)
  expect_length(session_requests, 1)
  final_headers <- session_requests[[1]] |>
    httr2::req_get_headers(redacted = "reveal")
  # The MD5 hash of zero bytes.
  expect_equal(final_headers$`X-Goog-Hash`, "md5=1B2M2Y8AsgTpgAmY7PhCfg==")
  expect_equal(metadata_list$path, "gs://b/empty.txt")
})

test_that("a resumable upload that GCS rejects for its MD5 hash at the final chunk stops", {
  recorder <- new.env()
  body <- charToRaw("hello")
  session_headers_list <- list(
    Location = "https://session.example/upload/1"
  )
  mock <- recording_mock(
    recorder,
    answer_absent_object(function(req) {
      if (grepl("uploadType=resumable", req$url, fixed = TRUE)) {
        session_resp <- httr2::response(
          status_code = 200,
          headers = session_headers_list
        )
        return(session_resp)
      }

      httr2::response_json(
        status_code = 400,
        body = list(
          error = list(
            message = "Provided MD5 hash doesn't match calculated MD5 hash."
          )
        )
      )
    })
  )

  httr2::with_mocked_responses(
    mock,
    gcs_upload_raw(body, "b", "o", upload_type = "resumable", token = "t")
  ) |>
    expect_error("do not match their MD5 hash")
  # The metadata read, the session start, and the final chunk.
  expect_length(recorder$requests, 3)
})

test_that("auto uploads use a resumable session only above the threshold", {
  recorder <- new.env()
  small_body <- as.raw(1:10)
  small_size <- length(small_body)
  large_body <- repeat_bytes(1:10, 300 * 1024)
  large_size <- length(large_body)
  small_mock <- fake_resumable_session(recorder, small_size)

  httr2::with_mocked_responses(
    small_mock,
    gcs_upload_raw(small_body, "b", "o", resumable_threshold = 100, token = "t")
  )
  small_first_url <- recorder$requests[[2]]$url
  large_mock <- fake_resumable_session(recorder, large_size)

  httr2::with_mocked_responses(
    large_mock,
    gcs_upload_raw(large_body, "b", "o", resumable_threshold = 100, chunk_size = 256 * 1024, token = "t")
  )
  large_first_url <- recorder$requests[[2]]$url

  expect_match(small_first_url, "uploadType=media")
  expect_match(large_first_url, "uploadType=resumable")
  expect_identical(recorder$stored, large_body)
})

test_that("chunk_size must be a multiple of 256 KiB", {
  body <- as.raw(1:10)

  gcs_upload_raw(body, "b", "o", chunk_size = 1000, token = "t") |>
    expect_error("multiple of 262,144")
})
