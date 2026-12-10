test_that("the load warning describes the download fallback when arrow lacks GCS support", {
  local_mocked_bindings(arrow_with_gcs = function() FALSE, .package = "arrow")

  load_warning <- rlang::catch_cnd(
    .onLoad("lib", "ojoutils"),
    classes = "warning"
  )
  warning_text <- conditionMessage(load_warning)

  expect_match(warning_text, "without GCS support")
  expect_match(warning_text, "download each whole object into memory")
  expect_match(warning_text, "col_select")
  expect_match(
    warning_text,
    "`gcs_open_dataset()` is not available",
    fixed = TRUE
  )
  expect_match(
    warning_text,
    "arrow.apache.org/docs/r/articles/install.html",
    fixed = TRUE
  )
})

test_that("ojoutils loads without a warning when arrow has GCS support", {
  local_mocked_bindings(arrow_with_gcs = function() TRUE, .package = "arrow")

  expect_no_warning(
    .onLoad("lib", "ojoutils")
  )
})
