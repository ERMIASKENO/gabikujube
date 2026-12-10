#!/usr/bin/env bats

@test "the release contract accepts complete sets and fails closed on partial releases" {
  python3 "${BATS_TEST_DIRNAME}/test_release_integrity.py"
}
