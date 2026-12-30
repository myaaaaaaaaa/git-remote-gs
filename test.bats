#!/usr/bin/env bats

setup() {
	bats_load_library bats-support
	bats_load_library bats-assert

	export GIT_TERMINAL_PROMPT=0

	export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
	mkdir -p "$TMPDIR"

	export GS_MOCK_DIR="${BATS_TEST_TMPDIR}/mock_gs"
	mkdir -p "${GS_MOCK_DIR}/mybucket"

	export REPO_DIR="${BATS_TEST_TMPDIR}/repo"
	mkdir -p "$REPO_DIR"

	export DEFAULT_REMOTE_URL="gs://mybucket/repo.bundle"
}

teardown() {
	# Invariant: git-remote-gs must always clean up its temp cache dir on exit.
	local leaked
	leaked="$(find "$TMPDIR" -maxdepth 1 -name 'git-remote-gs.*')"
	assert_equal "$leaked" ""
}

# --- Path & Git helpers ---

repo_path() {
	local repo="$1"
	printf '%s/%s\n' "$REPO_DIR" "$repo"
}

gs_mock_path() {
	local url="$1"
	printf '%s\n' "${url/gs:\/\//$GS_MOCK_DIR/}"
}

git_in() {
	local repo="$1"
	shift
	git -C "$(repo_path "$repo")" "$@"
}

set_git_identity() {
	local repo="$1"
	local name="${2:-$repo}"
	local email="${3:-${repo}@test.com}"
	git_in "$repo" config user.name "$name"
	git_in "$repo" config user.email "$email"
}

# Preserve trailing newlines exactly (unlike command substitution / bats `run`).
read_file_exact() {
	local path="$1"
	local out_var="$2"
	local content
	content="$(cat "$path"; printf 'x')"
	printf -v "$out_var" '%s' "${content%x}"
}

# --- Repository fixture helpers ---

init_repo() {
	local repo="$1"
	local remote_url="${2:-$DEFAULT_REMOTE_URL}"
	mkdir -p "$(repo_path "$repo")"
	git_in "$repo" init -b main
	set_git_identity "$repo"
	git_in "$repo" remote add origin "$remote_url"
}

commit_file() {
	local repo="$1"
	local filename="$2"
	local content="$3"
	local message="$4"
	local file_path
	file_path="$(repo_path "$repo")/${filename}"
	mkdir -p "$(dirname "$file_path")"
	printf '%s\n' "$content" > "$file_path"
	git_in "$repo" add "$filename"
	git_in "$repo" commit -m "$message"
}

clone_repo() {
	local dest_repo="$1"
	local remote_url="${2:-$DEFAULT_REMOTE_URL}"
	local dest
	dest="$(repo_path "$dest_repo")"
	git clone "$remote_url" "$dest"
	assert [ -d "${dest}/.git" ]
	set_git_identity "$dest_repo"
}

seed_remote() {
	local repo="$1"
	local remote_url="${2:-$DEFAULT_REMOTE_URL}"
	local filename="${3:-README.md}"
	local content="${4:-hello}"
	local message="${5:-initial}"
	init_repo "$repo" "$remote_url"
	commit_file "$repo" "$filename" "$content" "$message"
	git_in "$repo" push origin main
	assert_remote_bundle_valid "$remote_url" "$repo"
}

setup_synced_repos() {
	local repo1="$1"
	local repo2="$2"
	local remote_url="${3:-$DEFAULT_REMOTE_URL}"
	local filename="${4:-README.md}"
	local content="${5:-hello}"
	local message="${6:-initial}"
	seed_remote "$repo1" "$remote_url" "$filename" "$content" "$message"
	clone_repo "$repo2" "$remote_url"
	assert_upstream_matches_head "$repo2"
}

# --- Mock GCS helpers ---

write_remote_bundle() {
	local url="$1"
	local content="$2"
	local bundle
	bundle="$(gs_mock_path "$url")"
	mkdir -p "$(dirname "$bundle")"
	printf '%s' "$content" > "$bundle"
}

write_remote_gz_bundle() {
	local url="$1"
	local content="$2"
	local bundle
	bundle="$(gs_mock_path "$url")"
	mkdir -p "$(dirname "$bundle")"
	printf '%s' "$content" | gzip > "$bundle"
}

truncate_remote_bundle() {
	local url="$1"
	local bundle size
	bundle="$(gs_mock_path "$url")"
	size=$(stat -c%s "$bundle")
	truncate -s $((size / 2)) "$bundle"
}

corrupt_remote_bundle() {
	local url="$1"
	local content="${2:-corrupt bundle data}"
	write_remote_bundle "$url" "${content}"$'\n'
}

# --- Direct helper protocol harness ---

run_helper() {
	local url="$1"
	local input="$2"
	local repo="${3:-}"
	local helper
	local stdout_file="${BATS_TEST_TMPDIR}/helper.out"
	local stderr_file="${BATS_TEST_TMPDIR}/helper.err"

	helper="$(command -v git-remote-gs)"

	set +e
	if [[ -n "$repo" ]]; then
		(cd "$(repo_path "$repo")" && "$helper" origin "$url") \
			<<<"$input" >"$stdout_file" 2>"$stderr_file"
	else
		(cd "$BATS_TEST_TMPDIR" && "$helper" origin "$url") \
			<<<"$input" >"$stdout_file" 2>"$stderr_file"
	fi
	HELPER_RC=$?
	set -e

	read_file_exact "$stdout_file" HELPER_STDOUT
	read_file_exact "$stderr_file" HELPER_STDERR
}

assert_helper_protocol() {
	local expected_rc="$1"
	local expected_stdout="$2"
	local expected_stderr="${3:-}"
	assert_equal "$HELPER_RC" "$expected_rc"
	assert_equal "$HELPER_STDOUT" "$expected_stdout"
	assert_equal "$HELPER_STDERR" "$expected_stderr"
}

# --- Assertion helpers ---

assert_remote_bundle_valid() {
	local url="$1"
	local repo="${2:-}"
	local bundle tmp_bundle
	bundle="$(gs_mock_path "$url")"
	assert [ -s "$bundle" ]

	run gzip -t "$bundle"
	assert_success

	tmp_bundle="${BATS_TEST_TMPDIR}/verify.$$.bundle"
	gzip -dc "$bundle" > "$tmp_bundle"
	if [[ -n "$repo" ]]; then
		run git_in "$repo" bundle verify "$tmp_bundle"
	else
		run git bundle list-heads "$tmp_bundle"
	fi
	rm -f "$tmp_bundle"
	assert_success
	assert [ -n "$output" ]
}

remote_bundle_heads() {
	local url="$1"
	local bundle tmp_bundle
	bundle="$(gs_mock_path "$url")"
	tmp_bundle="${BATS_TEST_TMPDIR}/heads.$$.bundle"
	gzip -dc "$bundle" > "$tmp_bundle"
	git bundle list-heads "$tmp_bundle"
	rm -f "$tmp_bundle"
}

assert_remote_has_ref() {
	local url="$1"
	local ref="$2"
	local expected_sha="${3:-}"
	local heads
	heads="$(remote_bundle_heads "$url")"
	if [[ -n "$expected_sha" ]]; then
		assert_equal "$(printf '%s\n' "$heads" | grep -cx "${expected_sha} ${ref}")" "1"
	else
		assert_equal "$(printf '%s\n' "$heads" | grep -cE "^[0-9a-f]{40} ${ref}\$")" "1"
	fi
}

assert_remote_missing_ref() {
	local url="$1"
	local ref="$2"
	local heads
	heads="$(remote_bundle_heads "$url")"
	assert_equal "$(printf '%s\n' "$heads" | grep -cE "^[0-9a-f]{40} ${ref}\$")" "0"
}

assert_commit_count() {
	local repo="$1"
	local expected="$2"
	assert_equal "$(git_in "$repo" rev-list --count HEAD)" "$expected"
}

assert_file_content() {
	local repo="$1"
	local filename="$2"
	local expected="$3"
	assert_equal "$(cat "$(repo_path "$repo")/${filename}")" "$expected"
}

assert_last_commit_message() {
	local repo="$1"
	local expected="$2"
	assert_equal "$(git_in "$repo" log -1 --pretty=%B)" "$expected"
}

assert_upstream_matches_head() {
	local repo="$1"
	assert_equal "$(git_in "$repo" rev-parse '@{upstream}')" "$(git_in "$repo" rev-parse HEAD)"
}

assert_no_commit_matching() {
	local repo="$1"
	local pattern="$2"
	run git_in "$repo" log --grep="$pattern"
	assert_success
	assert_output ""
}

assert_clone_fails() {
	local url="$1"
	local repo="$2"
	local expected_error="$3"
	run git clone "$url" "$(repo_path "$repo")"
	assert_failure
	assert_output --partial "$expected_error"
	assert [ ! -d "$(repo_path "$repo")" ]
}

assert_unsupported_push_rejected() {
	local repo="$1"
	local url="$2"
	local expected_main_sha="$3"
	shift 3
	run git_in "$repo" push origin "$@"
	assert_failure
	assert_remote_bundle_valid "$url"
	assert_remote_has_ref "$url" refs/heads/main "$expected_main_sha"
}

# --- Tests: core workflows ---

@test "push to and clone from gs" {
	seed_remote repo1

	clone_repo repo2
	assert_commit_count repo2 1
	assert_file_content repo2 README.md "hello"
	assert_upstream_matches_head repo2
}

@test "push, clone, push from second, pull from first" {
	setup_synced_repos repo1 repo2

	assert_commit_count repo2 1
	commit_file repo2 README.md "world" "update"
	git_in repo2 push origin main
	assert_remote_bundle_valid "$DEFAULT_REMOTE_URL"

	git_in repo1 fetch origin
	git_in repo1 rebase origin/main
	assert_commit_count repo1 2
	assert_file_content repo1 README.md "world"
}

@test "clone nonexistent repo, commit, and push" {
	local url="gs://mybucket/empty.bundle"

	# Clone a non-existent bundle yields an empty repository
	clone_repo repo_empty "$url"
	commit_file repo_empty README.md "initialized" "initial"
	git_in repo_empty push
	assert_upstream_matches_head repo_empty
	assert_remote_bundle_valid "$url"

	# Verify by cloning the newly created remote bundle into another repo
	clone_repo repo_clone "$url"
	assert_commit_count repo_clone 1
	assert_file_content repo_clone README.md "initialized"
}

@test "conflicting non-fast-forward push is rejected and preserves remote commit" {
	setup_synced_repos repo1 repo2 "$DEFAULT_REMOTE_URL" file.txt "base" "base commit C"

	# repo1 creates and pushes commit D1
	commit_file repo1 file.txt "change D1" "commit D1"
	git_in repo1 push origin main

	# repo2 creates conflicting commit D2 without fetching D1
	commit_file repo2 file.txt "change D2" "commit D2"

	# Non-fast-forward push must fail and be rejected
	run git_in repo2 push origin main
	assert_failure
	assert_output --partial "non-fast-forward"

	# Remote repository must still preserve D1
	assert_remote_bundle_valid "$DEFAULT_REMOTE_URL"
	clone_repo repo3
	assert_commit_count repo3 2
	assert_file_content repo3 file.txt "change D1"
	assert_last_commit_message repo3 "commit D1"
}

@test "force push overwrites conflicting remote commit" {
	setup_synced_repos repo1 repo2 "$DEFAULT_REMOTE_URL" file.txt "base" "base commit C"

	# repo1 creates and pushes commit D1
	commit_file repo1 file.txt "change D1" "commit D1"
	git_in repo1 push origin main

	# repo2 creates conflicting commit D2
	commit_file repo2 file.txt "change D2" "commit D2"

	# Normal push fails
	run git_in repo2 push origin main
	assert_failure

	# Force push succeeds
	git_in repo2 push --force origin main
	assert_remote_bundle_valid "$DEFAULT_REMOTE_URL"

	# Remote repository must now have D2, with D1 overwritten
	clone_repo repo3
	assert_commit_count repo3 2
	assert_file_content repo3 file.txt "change D2"
	assert_last_commit_message repo3 "commit D2"
	assert_no_commit_matching repo3 "commit D1"
}

# --- Tests: corrupt & error paths ---

@test "clone fails loudly on truncated bundle (partial download)" {
	local url="gs://mybucket/truncated.bundle"

	seed_remote repo1 "$url"
	truncate_remote_bundle "$url"

	assert_clone_fails "$url" repo2 "unexpected end of file"
}

@test "clone fails loudly on corrupted bundle header" {
	local url="gs://mybucket/corrupted.bundle"

	corrupt_remote_bundle "$url"

	assert_clone_fails "$url" repo2 "not in gzip format"
}

@test "clone fails loudly on 0-byte remote bundle" {
	local url="gs://mybucket/zero.bundle"

	write_remote_bundle "$url" ""

	assert_clone_fails "$url" repo2 "unexpected end of file"
}

@test "clone fails loudly on valid gzip wrapping non-bundle bytes" {
	local url="gs://mybucket/badgz.bundle"

	write_remote_gz_bundle "$url" $'not a git bundle\n'

	assert_clone_fails "$url" repo2 "does not look like a v2 or v3 bundle file"
}

@test "push fails loudly when gcloud upload fails" {
	local url="gs://mybucket/upload-fail.bundle"

	seed_remote repo1 "$url"
	commit_file repo1 README.md "updated" "second"

	run env GCLOUD_MOCK_FAIL_ON=upload GCLOUD_MOCK_FAIL_MSG="simulated upload failure" \
		git -C "$(repo_path repo1)" push origin main
	assert_failure
	assert_output --partial "simulated upload failure"

	# Remote bundle must remain at the original valid single-commit state
	assert_remote_bundle_valid "$url"
	clone_repo repo2 "$url"
	assert_commit_count repo2 1
	assert_file_content repo2 README.md "hello"
}

# --- Tests: special characters ---

@test "push and clone preserve filenames and commit messages with spaces" {
	local url="gs://mybucket/spaces.bundle"

	init_repo repo1 "$url"
	commit_file repo1 "dir with spaces/my file.txt" "spaced content" "commit with spaces"
	git_in repo1 push origin main
	assert_remote_bundle_valid "$url"

	clone_repo repo2 "$url"
	assert_file_content repo2 "dir with spaces/my file.txt" "spaced content"
	assert_last_commit_message repo2 "commit with spaces"
}

# --- Tests: direct remote-helper protocol ---

@test "helper capabilities emits exact protocol lines and terminator" {
	run_helper "$DEFAULT_REMOTE_URL" "capabilities"
	assert_helper_protocol 0 $'fetch\npush\n\n' ""
}

@test "helper list emits valid oid-ref lines and single blank terminator" {
	local main_sha line line_count=0

	seed_remote repo1
	main_sha="$(git_in repo1 rev-parse HEAD)"

	run_helper "$DEFAULT_REMOTE_URL" "list"
	assert_equal "$HELPER_RC" 0
	assert_equal "$HELPER_STDERR" ""
	# Must end with a single blank line (not zero, not two).
	assert [ "${HELPER_STDOUT%$'\n\n'}" != "$HELPER_STDOUT" ]
	assert [ "${HELPER_STDOUT%$'\n\n\n'}" = "$HELPER_STDOUT" ]

	while IFS= read -r line; do
		if [[ -z "$line" ]]; then
			continue
		fi
		assert_equal "$(printf '%s\n' "$line" | grep -cE '^[0-9a-f]{40} (HEAD|refs/.+)$')" "1"
		line_count=$((line_count + 1))
	done <<< "${HELPER_STDOUT%$'\n\n'}"

	assert [ "$line_count" -ge 2 ]
	assert_equal "$(printf '%s' "$HELPER_STDOUT" | grep -cx "${main_sha} refs/heads/main")" "1"
	assert_equal "$(printf '%s' "$HELPER_STDOUT" | grep -cx "${main_sha} HEAD")" "1"
}

@test "helper ignores unknown commands gracefully" {
	run_helper "$DEFAULT_REMOTE_URL" $'option verbosity 1\ncapabilities'
	assert_helper_protocol 0 $'fetch\npush\n\n' ""
}

@test "helper handles multiple batches in one session" {
	local url="gs://mybucket/multibatch.bundle"
	local main_sha

	seed_remote repo1 "$url"
	main_sha="$(git_in repo1 rev-parse HEAD)"

	run_helper "$url" \
		$'capabilities\nfetch '"${main_sha}"$' refs/heads/main\n\npush refs/heads/main:refs/heads/main\n' \
		repo1
	assert_helper_protocol 0 $'fetch\npush\n\n\nok refs/heads/main\n\n' ""
	assert_remote_bundle_valid "$url"
	assert_remote_has_ref "$url" refs/heads/main "$main_sha"
}

@test "helper executes fetch before push when combined in one batch" {
	local url="gs://mybucket/fetchpush.bundle"
	local main_sha

	seed_remote repo1 "$url"
	main_sha="$(git_in repo1 rev-parse HEAD)"

	run_helper "$url" \
		$'fetch '"${main_sha}"$' refs/heads/main\npush refs/heads/main:refs/heads/main\n' \
		repo1
	assert_helper_protocol 0 $'\nok refs/heads/main\n\n' ""
	assert_remote_bundle_valid "$url"
}

# --- Tests: gcloud wrapper ---

@test "blobcp invokes gcloud storage cp --quiet with stderr redirection" {
	local url="gs://mybucket/gcloud-wrapper.bundle"
	local gcloud_log="${BATS_TEST_TMPDIR}/gcloud.log"
	local main_sha

	init_repo repo1 "$url"
	commit_file repo1 README.md "wrapper content" "wrapper commit"
	main_sha="$(git_in repo1 rev-parse HEAD)"

	# Upload redirects gcloud stdout to stderr so protocol stdout stays clean
	GCLOUD_MOCK_NOISE=1 GCLOUD_MOCK_LOG="$gcloud_log" \
		run_helper "$url" $'push refs/heads/main:refs/heads/main\n' repo1
	assert_equal "$HELPER_RC" 0
	assert_equal "$HELPER_STDOUT" $'ok refs/heads/main\n\n'
	assert_equal "$HELPER_STDERR" $'gcloud noisy stdout\ngcloud diagnostic stderr\n'
	assert_equal "$(grep -cE '^storage cp --quiet .+ gs://mybucket/gcloud-wrapper\.bundle$' "$gcloud_log")" "1"
	assert_remote_bundle_valid "$url" repo1

	# Download in a fresh session redirects gcloud stdout to stderr
	: > "$gcloud_log"
	GCLOUD_MOCK_NOISE=1 GCLOUD_MOCK_LOG="$gcloud_log" \
		run_helper "$url" "list"
	assert_equal "$HELPER_RC" 0
	assert_equal "$HELPER_STDERR" $'gcloud noisy stdout\ngcloud diagnostic stderr\n'
	assert_equal "$(grep -cE '^storage cp --quiet gs://mybucket/gcloud-wrapper\.bundle .+\.gz$' "$gcloud_log")" "1"
	assert_equal "$(printf '%s' "$HELPER_STDOUT" | grep -cx "${main_sha} refs/heads/main")" "1"

	# Failing gcloud upload must propagate non-zero exit status
	: > "$gcloud_log"
	GCLOUD_MOCK_NOISE=1 GCLOUD_MOCK_LOG="$gcloud_log" GCLOUD_MOCK_FAIL=1 \
		run_helper "$url" $'push refs/heads/main:refs/heads/main\n' repo1
	assert [ "$HELPER_RC" -ne 0 ]
	assert_equal "$HELPER_STDERR" $'gcloud noisy stdout\ngcloud diagnostic stderr\n'
}

# --- Tests: single-branch contract & known bugs (pending git-remote-gs fixes) ---

@test "clone fails loudly on non-404 gcloud download error" {
	skip "pending git-remote-gs fix: distinguish non-404 gcloud download errors"
	local url="gs://mybucket/forbidden.bundle"

	seed_remote repo1 "$url"

	run env GCLOUD_MOCK_FAIL_MSG="ERROR: (gcloud.storage.cp) HTTPError 403: Access denied" \
		git clone "$url" "$(repo_path repo2)"
	assert_failure
	assert_output --partial "HTTPError 403: Access denied"
	assert [ ! -d "$(repo_path repo2)" ]
}

@test "helper fetch fails loudly on valid gzip wrapping non-bundle bytes" {
	skip "pending git-remote-gs fix: validate bundle during fetch"
	local url="gs://mybucket/fetch-badgz.bundle"

	write_remote_gz_bundle "$url" $'not a git bundle\n'

	run_helper "$url" $'fetch 0000000000000000000000000000000000000000 refs/heads/main\n'
	assert [ "$HELPER_RC" -ne 0 ]
	assert_equal "$(printf '%s' "$HELPER_STDERR" | grep -c 'does not look like a v2 or v3 bundle file')" "1"
}

@test "helper supports double push and fresh list after push in one session" {
	skip "pending git-remote-gs fix: support double push and refresh cached bundle"
	local url="gs://mybucket/multiop.bundle"
	local c1 c2

	seed_remote repo1 "$url"
	c1="$(git_in repo1 rev-parse HEAD)"
	commit_file repo1 README.md "updated" "second commit"
	c2="$(git_in repo1 rev-parse HEAD)"

	run_helper "$url" \
		$'list\npush refs/heads/main:refs/heads/main\n\npush refs/heads/main:refs/heads/main\n\nlist' \
		repo1
	assert_helper_protocol 0 \
		"${c1}"$' refs/heads/main\n'"${c1}"$' HEAD\n\nok refs/heads/main\n\nok refs/heads/main\n\n'"${c2}"$' refs/heads/main\n'"${c2}"$' HEAD\n\n' \
		""
	assert_remote_bundle_valid "$url"
	assert_remote_has_ref "$url" refs/heads/main "$c2"
}

@test "pushing main does not leak unrelated local branches or remote-tracking refs" {
	skip "pending git-remote-gs fix: bundle only pushed branch instead of --all"
	local url="gs://mybucket/no-leak.bundle"
	local main_sha

	init_repo repo1 "$url"
	commit_file repo1 README.md "main" "main commit"
	main_sha="$(git_in repo1 rev-parse HEAD)"
	git_in repo1 checkout -b secret
	commit_file repo1 secret.txt "top secret" "secret commit"
	git_in repo1 checkout main
	git_in repo1 update-ref refs/remotes/origin/stale "$main_sha"

	git_in repo1 push origin main
	assert_remote_bundle_valid "$url"
	assert_remote_has_ref "$url" refs/heads/main "$main_sha"
	assert_remote_missing_ref "$url" refs/heads/secret
	assert_remote_missing_ref "$url" refs/remotes/origin/stale
}

@test "pushing multiple branches fails loudly and preserves remote bundle" {
	skip "pending git-remote-gs fix: reject multi-branch push"
	local url="gs://mybucket/reject-multibranch.bundle"
	local main_sha

	seed_remote repo1 "$url"
	main_sha="$(git_in repo1 rev-parse HEAD)"
	git_in repo1 checkout -b extra
	commit_file repo1 extra.txt "extra" "extra commit"
	git_in repo1 checkout main

	assert_unsupported_push_rejected repo1 "$url" "$main_sha" main extra
	assert_remote_missing_ref "$url" refs/heads/extra
}

@test "deleting a remote branch fails loudly and preserves remote bundle" {
	skip "pending git-remote-gs fix: reject remote branch deletion"
	local url="gs://mybucket/reject-delete.bundle"
	local main_sha

	seed_remote repo1 "$url"
	main_sha="$(git_in repo1 rev-parse HEAD)"

	assert_unsupported_push_rejected repo1 "$url" "$main_sha" --delete main
}

@test "asymmetric src:dst push fails loudly and preserves remote bundle" {
	skip "pending git-remote-gs fix: reject asymmetric src:dst push"
	local url="gs://mybucket/reject-asym.bundle"
	local main_sha

	seed_remote repo1 "$url"
	main_sha="$(git_in repo1 rev-parse HEAD)"
	git_in repo1 checkout -b feature
	commit_file repo1 feature.txt "feat" "feature commit"
	git_in repo1 checkout main

	assert_unsupported_push_rejected repo1 "$url" "$main_sha" feature:published
	assert_remote_missing_ref "$url" refs/heads/published
	assert_remote_missing_ref "$url" refs/heads/feature
}
