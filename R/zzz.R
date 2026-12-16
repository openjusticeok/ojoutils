# Without arrow's GCS support, the read helpers fall back to downloading each
# object into memory, so the warning describes that fallback.
.onLoad <- function(libname, pkgname) {
  if (!arrow::arrow_with_gcs()) {
    cli::cli_warn(c(
      "arrow was built without GCS support.",
      "i" = "ojoutils still works, but reads download each whole object into memory instead of streaming it.",
      "*" = "Large files need memory for the whole file.",
      "*" = "{.arg col_select} does not reduce what is downloaded.",
      "*" = "{.fn gcs_open_dataset} is not available.",
      "i" = "To install arrow with GCS support, see {.url https://arrow.apache.org/docs/r/articles/install.html}."
    ))
  }
}
