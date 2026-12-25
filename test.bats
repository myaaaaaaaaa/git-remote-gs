#!/usr/bin/env bats

setup() {
	bats_load_library bats-support
	bats_load_library bats-assert

	export GIT_TERMINAL_PROMPT=0

	export GS_MOCK_DIR="${BATS_TEST_TMPDIR}/mock_gs"
	mkdir -p "${GS_MOCK_DIR}/mybucket"

	export REPO_DIR="${BATS_TEST_TMPDIR}/repo"
	mkdir -p "$REPO_DIR"

	export DEFAULT_REMOTE_URL="gs://mybucket/repo.bundle"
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
	git clone "$remote_url" "$(repo_path "$dest_repo")"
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
}

# --- Mock GCS helpers ---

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
	local bundle
	bundle="$(gs_mock_path "$url")"
	mkdir -p "$(dirname "$bundle")"
	printf '%s\n' "$content" > "$bundle"
}

# --- Assertion helpers ---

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

# --- Tests ---

@test "push to and clone from gs" {
	init_repo repo1
	commit_file repo1 README.md "hello" "initial"
	git_in repo1 push origin main

	clone_repo repo2
	assert_commit_count repo2 1
	assert_file_content repo2 README.md "hello"
}

@test "push, clone, push from second, pull from first" {
	setup_synced_repos repo1 repo2

	assert_commit_count repo2 1
	commit_file repo2 README.md "world" "update"
	git_in repo2 push origin main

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

	# Verify by cloning the newly created remote bundle into another repo
	clone_repo repo_clone "$url"
	assert_commit_count repo_clone 1
	assert_file_content repo_clone README.md "initialized"
}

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

	# Remote repository must now have D2, with D1 overwritten
	clone_repo repo3
	assert_commit_count repo3 2
	assert_file_content repo3 file.txt "change D2"
	assert_last_commit_message repo3 "commit D2"
	assert_no_commit_matching repo3 "commit D1"
}
