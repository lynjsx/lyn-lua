-- The test suites, in run order. Shared by tests/run.lua (the CI gate) and tests/coverage.lua.
return {
  "test_utils_and_config",
  "test_compiler_and_jsx",
  "test_parity",
  "test_runtime_http_routing",
  "test_db_and_orm",
  "test_auth_oauth_rbac_validation",
  "test_storage_mail_queue_schedule_live_mesh",
  "test_studio_admin_hmr_dev",
  "test_uikit_lsp_cli_testing",
  "test_demo_apps",
  "test_common_hardening",
  "test_hardening_round2",
  "test_hardening_round3",
  "test_doc_challenge",
  "test_reactive_if",
  "test_align_bugs",
}
