# ojoutils (development version)

## Breaking Changes

- `gcs_read_csv()`, `gcs_write_csv()`, and `gcs_list_objects()` authenticate with a gargle token from `gcs_token()` instead of the global state that `gcs_auth_bucket()` sets, so `gcs_auth_bucket()` is no longer required before them. Each takes a new `token` argument, which defaults to `gcs_token()`. Writes and listings send httr2 requests instead of using arrow's GCS filesystem or `googleCloudStorageR`.
- `gcs_auth_bucket()` gets its token from `gcs_token()`, so it signs in only with Application Default Credentials or the attached service account on Google Cloud. It no longer falls back to gargle's other methods, such as a browser sign-in as you. Run `gcloud auth application-default login` before calling it.

## New Features

- `gcs_token()` fetches a token for the GCS helpers from Application Default Credentials (ADC), or from the attached service account on Google Cloud. After `gcloud auth application-default login --impersonate-service-account`, the token belongs to that service account; reading that file needs a gargle that includes r-lib/gargle#311, which the opi Nix shell installs; elsewhere, install the fork with `renv::install("anthonyokc/gargle@impersonated-adc")`. When gargle cannot read the file, `gcs_token()` stops with both options and names the installed gargle when it is older than 1.7.0.9000. When `CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT` is set but the ADC file holds your own login, `gcs_token()` warns that R runs with all of your access and gives the fix, `gcloud auth application-default login --impersonate-service-account=<account>`. When no token can be fetched, it stops and names the same command; `gcloud auth login --update-adc` does not act as the service account. `gcs_token()` returns the same token until 5 minutes before it expires, or until the ADC file changes.
- `gcs_upload_raw()` and `gcs_download_raw()` transfer bytes. Requests make up to 5 attempts on status 408, 429, 500, 502, 503, and 504 and on dropped connections, which Google's retry strategy (<https://cloud.google.com/storage/docs/retry-strategy>) lists as transient. Errors include the message that GCS returned.
- Transfers check their bytes with checksums, as Google's data validation guidance describes (<https://cloud.google.com/storage/docs/data-validation>). Uploads send the MD5 hash of the bytes in `X-Goog-Hash`, so GCS rejects bytes that changed in transit, and the upload stops with a message that says so. `gcs_download_raw()`, and the reads and `gcs_read_excel()` that use it, compare the bytes with the MD5 hash in the `x-goog-hash` response header, or with its CRC32C checksum when the object has no MD5 hash, and stop when they differ. CRC32C comes from digest (>= 0.6.33).
- `gcs_read_parquet()`, `gcs_write_parquet()`, and `parquet_raw()` read and write Parquet. Reads stream through arrow's GCS filesystem with the token from `gcs_token()`, so they hold no copy of the object in memory and write nothing to disk. Writes serialize in memory.
- `gcs_read_csv()` and `gcs_read_parquet()` pass `...` to `arrow::read_csv_arrow()` and `arrow::read_parquet()`, for example `col_select` to keep some columns or `as_data_frame = FALSE` to keep an Arrow Table. With `col_select`, a streamed Parquet read fetches only those columns' bytes from GCS.
- When arrow was built without GCS support, the warning on load now describes the fallback instead of saying that GCS functions will not work: reads download each whole object into memory instead of streaming it, so large files need memory for the whole file, `col_select` does not reduce what is downloaded, and `gcs_open_dataset()` is not available.
- `gcs_read_excel()` reads an Excel worksheet from GCS. It downloads the workbook into memory and reads it with `fastexcel::read_excel()`, so no file touches disk. Pass `sheet` and other `fastexcel::read_excel()` arguments through `...`. fastexcel is in Suggests, and the `Remotes` field points at `anthonyokc/fastexcel`, so `pak` and `remotes` install it from GitHub.
- `gcs_open_dataset()` opens one object, or every object under a prefix, as a lazy arrow Dataset through arrow's GCS filesystem, authenticated with the token from `gcs_token()`. dplyr verbs build a query, and `collect()` runs it, so a Parquet read fetches only the columns that the query uses. `...` goes to `arrow::open_dataset()`, for example `format = "csv"`. It needs arrow built with GCS support and stops without it.
- `tar_gcs_parquet()` creates a target that writes Parquet to GCS and stores the object metadata.
- `gcs_upload_raw()`, `gcs_write_csv()`, and `gcs_write_parquet()` accept `overwrite = FALSE`, which stops instead of replacing an existing object with different content. Every upload sends a generation precondition, as Google recommends (<https://cloud.google.com/storage/docs/request-preconditions>): `0` with `overwrite = FALSE`, and with `overwrite = TRUE` the generation that a metadata read finds just before the upload (`0` when the object does not exist). A retried request therefore cannot replace an object that another writer stored. When GCS refuses an upload with status 412, the upload returns the stored object if its MD5 hash matches the uploaded bytes, and stops otherwise; this covers media uploads, resumable session starts, and final chunks. With `overwrite = TRUE`, an account that cannot read objects (GCS answers the metadata read with 403, for example with only `roles/storage.objectCreator`) uploads without a precondition, as before, and sees a message once per session for each bucket that retries can then save the file twice; granting `storage.objects.get` (for example `roles/storage.objectViewer` or `roles/storage.objectUser`) turns the precondition back on.
- `gcs_upload_raw()`, `gcs_write_csv()`, and `gcs_write_parquet()` accept `upload_type`. `"auto"` (the default) uses a resumable upload above 5 MiB, which sends 8 MiB chunks. After a failed chunk, it waits a random 1 to 2, 1 to 4, 1 to 8, ... seconds (at most 60), as Google's retry strategy recommends, and resumes from the bytes GCS already holds. `max_tries` (default 5) limits the attempts per chunk. The final chunk sends the MD5 hash of the whole object in `X-Goog-Hash`.

## Deprecations

- `gcs_auth_bucket()` is deprecated and warns when called. The ojoutils GCS helpers sign in on each call, so they no longer need it. To sign in googleCloudStorageR directly, use `googleCloudStorageR::gcs_auth(token = gcs_token())` and `googleCloudStorageR::gcs_global_bucket()`. It still works in 0.4.0, and googleCloudStorageR stays in Imports until a later release removes the function.
- `gcs_read_csv()` still cleans column names by default, but it now warns that the cleaning is deprecated. ojoutils 0.5.0 moves the cleaning out of `gcs_read_csv()` and deprecates the `clean_names` argument, and a later release removes the argument. To keep clean names, pipe the result into `janitor::clean_names()`: `gcs_read_csv(bucket, object, clean_names = FALSE) |> janitor::clean_names()`. Passing `clean_names = FALSE` gets the 0.5.0 behavior now and does not warn in 0.4.0.

## Bug Fixes

- `tar_gcs_csv()` calls `ojoutils::gcs_write_csv()` with the package name, so the pipeline no longer needs to attach ojoutils.

# ojoutils 0.3.1 (2026-12-02)

- Changes reference to quarto templates to use updated `opi-` prefixed repo and template names

# ojoutils 0.3.0 (2026-05-04)

## Breaking Changes

- `ojo_use_template()` has been completely rewritten with a new API:
  - Changed from separate `base_dir` and `project_name` parameters to a single `path` parameter
  - Project names must now be in **kebab-case** format (lowercase letters, numbers, and hyphens only)
  - Automatically creates the directory if it doesn't exist
  - Aborts with an error if the directory already exists and is non-empty

## New Features

- `ojo_use_template()` now supports **full interactive mode** - when called without arguments in an interactive R session, it prompts for:
  - Project name (with kebab-case validation)
  - Parent directory location
  - Template type (website or report)
- Added support for two distinct templates:
  - `"website"` (default) - Multi-page Quarto website from `okpolicy-website-template`
  - `"report"` - Single-page Quarto report from `okpolicy-report-template`
- New `cli_yeah()` helper function for interactive yes/no confirmations with styled cli output

## Improvements

- Template validation uses `rlang::arg_match()` for better error messages
- Friendly template names ("website", "report") are mapped internally to GitHub repository specs
- Extracted CLI helper functions to `R/cli.R` for reuse across the package

# ojoutils 0.2.0 (2026-04-23)

- Adds Google Cloud Storage (GCS) utilities: `gcs_auth_bucket()`, `gcs_read_csv()`, `gcs_write_csv()`, `gcs_list_objects()`, and `tar_gcs_csv()` for working with GCS via the arrow package.
- Adds `count_interval()` function with Rust and Arrow backend for counting active intervals over time periods.
- Adds `README.Rmd` and `README.md` to repo.
- Fixes `ojo_parse_county()` to eliminate dplyr 1.2.0 deprecation warning by replacing `case_when()` with if/else statements.

# ojoutils 0.1.3

# ojoutils 0.1.2 (2024-03-12)

- Adds `ojo_use_template` function to make it easier to add a new blank Quarto report to a project repository.
- Adds `dir_empty`, styled in `{fs}` fashion, to easily check whether a directory is, well, empty.

# ojoutils 0.1.1 (2023-07-08)

- Adds `ojo_parse_county` function for standardizing Oklahoma county names, optionally specifying the case of the result.
- Adds `ojo_counties` object which is a vector of Oklahoma county names in lowercase. This is also used internally by `ojo_parse_county`.

# ojoutils 0.1.0 (2023-07-07)

- Adds function `limit` which works like `head` but is helpful for when your brain is in SQL mode.
