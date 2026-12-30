# git-remote-gs

A minimalist Git remote helper for Google Cloud Storage (`gs://`).

## Overview

`git-remote-gs` allows using Google Cloud Storage buckets as Git remotes without running a dedicated Git server. Each remote repository is represented as a single Git bundle file stored in a GCS bucket.

* **Serverless storage**: Leverages standard GCS object storage for hosting Git repositories.
* **Git bundle architecture**: Entire repository history and references are serialized into Git bundle files for push and fetch operations.
* **Empty repository bootstrapping**: Cloning a nonexistent bundle URL initializes an empty local repo ready for initial commits and pushes.

## Installation

Install and manage using Nix. Other methods are not supported.

* **Install to profile**:
  ```sh
  nix profile add github:myaaaaaaaaa/git-remote-gs
  ```

* **Upgrade**:
  ```sh
  nix profile upgrade --refresh git-remote-gs
  ```

* **Run in a temporary shell**:
  ```sh
  nix shell github:myaaaaaaaaa/git-remote-gs
  ```

* **Run directly** (mostly for testing and debugging):
  ```sh
  nix run github:myaaaaaaaaa/git-remote-gs
  ```

## Usage

Once installed in your `$PATH` as `git-remote-gs`, Git automatically invokes it for any `gs://` remote URLs:

```sh
git clone gs://my-bucket/my-repo.bundle
```

Starting a new repository requires no remote setup or bucket pre-configuration. Cloning a nonexistent bundle yields an empty repository whose first push creates the remote bundle transparently, making bootstrapping frictionless and identical to working with an existing repo:

```sh
git clone gs://my-bucket/new-repo.bundle
cd new-repo
git commit --allow-empty -m "initial commit"
git push
```

## Scope and Limitations

`git-remote-gs` is intentionally minimalist and designed around a **single-branch workflow**: pull from one central bundle in GCS, make edits on that branch, and push back.

* **Single-branch repos only**: Multi-branch pushes, pushing a different branch than the remote's existing branch, ref deletions (`git push --delete`), and asymmetric refspecs (`src:dst`) are not supported.
* **Nix-wrapped installation only**: Running the raw `git-remote-gs` script outside its Nix package wrapper is not supported.

## Best Practices

Using a consistent filename extension (such as `.bundle`) makes your repositories easily discoverable across buckets and projects with a single command:

```sh
(
EXT="bundle"

projects=$(gcloud projects list --format="value(projectId)")
for project in $projects; do
    echo "Project: $project"
    gcloud storage ls "gs://*/**.${EXT}" --project="$project"
done
)
```
