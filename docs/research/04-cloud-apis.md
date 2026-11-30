# 04 — Cloud API brief: Google Drive, Dropbox, SFTP

Status: research brief, written 2026-11-27 by worker-2. Sources are limited to official Google, Dropbox, Apple, IETF and OpenSSH documentation and the libraries' own repositories. Nothing was fetched from the product studied in 01-product.md. No cloud projects or accounts were created.

**How to read this document.** Every factual line carries the URL of the official page it comes from. A `[src](…)` link at the end of a sub-bullet names the page for that bullet's group. Lines tagged **Design** are our own recommendations, derived from the cited facts; they are not claims about any API, and all of §5 is Design. **UNVERIFIED** marks anything the docs did not confirm. Capability references such as "Must 4" point to the list in 01-product.md §12.

---

## 0. Summary for the implementer

- **Google: use "Personal mode".** Create the OAuth client through Google's Personal mode onboarding. That project type needs no verification, has no user cap, avoids the 7-day test-user token expiry and shows no unverified-app screen. It works only for the Google account that created it. https://support.google.com/cloud/answer/15544987 · https://support.google.com/cloud/answer/15549945
- **Avoid External + Testing.** In that mode, refresh tokens expire after 7 days whenever Drive scopes are requested. https://developers.google.com/identity/protocols/oauth2 (section "Refresh token expiration")
- **Drive is ID-based, not path-based.** Names are not unique within a folder, and a file has exactly one parent. The file system layer must own the path-to-ID mapping and disambiguate duplicate names. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
- **Dropbox is path-based and case-insensitive** (but case-preserving). It also cannot do a case-only rename in one move. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/move-v-2
- **SFTP v3 RENAME fails if the target exists.** Use OpenSSH's `posix-rename@openssh.com` extension for atomic replace when the server advertises it. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.5) · https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.3)
- **Remote change detection, with no backend:** [src](https://developers.google.com/workspace/drive/api/guides/push)
  - Drive: poll `changes.list`. Drive push notifications need a public HTTPS webhook. https://developers.google.com/workspace/drive/api/guides/push
  - Dropbox: `list_folder/longpoll`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder-longpoll
  - SFTP: no change feed exists, so re-list directories on a timer. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (no notify message is defined in §3)

---

## 1. Google Drive API v3

### 1.1 OAuth 2.0 for a desktop app (our own client, PKCE)

- **Client type.** Create an OAuth client of type "Desktop app". Google states that desktop apps are public clients that cannot keep secrets confidential, and that you should always use PKCE. https://developers.google.com/identity/protocols/oauth2/native-app
- **PKCE.** Generate a fresh `code_verifier` for every authorization request. Send `code_challenge = BASE64URL(SHA256(verifier))` with method `S256`, which Google recommends over `plain`. https://developers.google.com/identity/protocols/oauth2/native-app
- **Redirect options in the desktop guide:** [src](https://developers.google.com/identity/protocols/oauth2/native-app)
  - Loopback IP: `http://127.0.0.1:port` or `http://[::1]:port`, listening on a random available port. https://developers.google.com/identity/protocols/oauth2/native-app
  - Custom URI scheme: reverse-DNS form, which must contain a period, e.g. `com.example.app:/oauth2redirect`. https://developers.google.com/identity/protocols/oauth2/native-app
  - The out-of-band (OOB) flow is deprecated and no longer supported. https://developers.google.com/identity/protocols/oauth2/native-app
  - UNVERIFIED: whether a Desktop-type client accepts a custom scheme on macOS, as opposed to only the iOS client type. The guide lists both redirect methods without tying either to a client type.
- **Use loopback on 127.0.0.1, not "localhost".** RFC 8252 requires authorization servers to allow any port for loopback redirects, and recommends the literal IP over "localhost". https://www.rfc-editor.org/rfc/rfc8252 (§7.3, §8.3)
- **No embedded web views.** Showing Google's authorization page in an embedded user-agent such as WKWebView is disallowed and produces an error. Use the system browser. https://developers.google.com/identity/protocols/oauth2/native-app (section on `disallowed_useragent`)
- **Token exchange.** POST to `https://oauth2.googleapis.com/token` with `client_id`, `code`, `code_verifier`, `grant_type=authorization_code` and `redirect_uri`. The guide marks `client_secret` as optional. https://developers.google.com/identity/protocols/oauth2/native-app (Step 5)
  - UNVERIFIED: whether the token endpoint actually accepts a Desktop client exchange without the secret.
  - **Design:** send the secret from our own client. It is not confidential for desktop apps, so a copy in the Keychain is enough.
- **Refresh tokens:** [src](https://developers.google.com/identity/protocols/oauth2/native-app)
  - Installed apps always receive a refresh token. https://developers.google.com/identity/protocols/oauth2/native-app
  - Incremental authorization is not supported for installed apps, so request every scope up front. https://developers.google.com/identity/protocols/oauth2/native-app
  - The token response may include `refresh_token_expires_in`. https://developers.google.com/identity/protocols/oauth2/native-app
- **Token sizes.** Authorization codes go up to 256 bytes, access tokens up to 2048 bytes and refresh tokens up to 512 bytes. Google may change these within the limits. https://developers.google.com/identity/protocols/oauth2
- **Why a refresh token stops working:** [src](https://developers.google.com/identity/protocols/oauth2)
  - the user revoked access [src](https://developers.google.com/identity/protocols/oauth2)
  - it went unused for 6 months [src](https://developers.google.com/identity/protocols/oauth2)
  - the account exceeded its maximum of live refresh tokens [src](https://developers.google.com/identity/protocols/oauth2)
  - time-based access expired [src](https://developers.google.com/identity/protocols/oauth2)
  - an admin restricted the service [src](https://developers.google.com/identity/protocols/oauth2)

  There is a limit of 100 refresh tokens per Google Account per client ID. Issuing a new one silently invalidates the oldest. https://developers.google.com/identity/protocols/oauth2
- **Revocation.** Revoking a token removes every scope granted to the project, across all of its clients. https://developers.google.com/identity/protocols/oauth2/native-app (section "Revoking a token")
- **DPoP (optional).** The guide documents optional DPoP-bound refresh tokens. **Design:** skip this for v1. https://developers.google.com/identity/protocols/oauth2/native-app

### 1.2 Scope choice and what it implies

| Scope | Class | What it allows | Source |
|---|---|---|---|
| `drive.file` | Non-sensitive (recommended) | Files the app created, or files the user opened or shared with the app via the Picker | https://developers.google.com/workspace/drive/api/guides/api-specific-auth |
| `drive.readonly` | Restricted | View and download all Drive files | https://developers.google.com/workspace/drive/api/guides/api-specific-auth |
| `drive` | Restricted | View and manage all Drive files | https://developers.google.com/workspace/drive/api/guides/api-specific-auth |
| `drive.metadata.readonly` | Restricted | Metadata only | https://developers.google.com/workspace/drive/api/guides/api-specific-auth |

- **Verification by class.** Non-sensitive scopes need only basic verification. Restricted scopes need restricted-scope verification, plus a security assessment if the data is stored on or sent through servers. https://developers.google.com/workspace/drive/api/guides/api-specific-auth
- **Who may use restricted Drive scopes in production:** only certain app categories, including "Backup and sync" apps that provide local sync of Drive files. https://developers.google.com/workspace/drive/api/guides/api-specific-auth
- **Publishing modes, and why Personal mode matters for us:** [src](https://support.google.com/cloud/answer/15549945)
  - *External + Testing:* up to 100 test users. Authorizations, including refresh tokens, expire 7 days after consent unless only basic profile scopes are requested. https://support.google.com/cloud/answer/15549945
  - *External + In production with unverified sensitive or restricted scopes:* the unverified-app screen appears and the user cap applies. https://support.google.com/cloud/answer/15549945 · https://support.google.com/cloud/answer/7454865
  - *Personal:* only the creator's account can authorize. No verification, no user cap, no 7-day test expiry and no unverified-app screen. [src](https://support.google.com/cloud/answer/15549945)
    - It is a one-time choice that cannot be converted to External or Internal later. [src](https://support.google.com/cloud/answer/15549945)
    - Any other account gets a `client_user_mismatch` error. [src](https://support.google.com/cloud/answer/15549945)
    - Workspace-managed accounts may still need admin configuration. [src](https://support.google.com/cloud/answer/15549945)

    https://support.google.com/cloud/answer/15549945 · https://support.google.com/cloud/answer/15544987
- **Design: scope recommendation for FlashDrive (Must 4)**
  - Use a Personal-mode project with the full `drive` scope if the owner wants existing Drive files to show up in Finder. *(Design)*
  - Use `drive.file` if the owner prefers a FlashDrive-managed area only (privacy first). With `drive.file`, files created by other apps stay invisible to us. *(Design)*
  - The restricted-scope penalties do not apply in Personal mode (per the help pages above). That makes `drive` workable for personal use. *(Design)*

### 1.3 Listing, paging, IDs and paths

- **Listing a folder:** `files.list` with `q="'<folderId>' in parents and trashed = false"`. https://developers.google.com/workspace/drive/api/guides/search-files
- **Use `fields`.** Without it, `files.list` returns only `kind`, `id`, `name`, `mimeType` and `resourceKey`. Request exactly the fields you need, e.g. `nextPageToken, files(id,name,mimeType,size,md5Checksum,modifiedTime,parents,trashed,version,headRevisionId)`. https://developers.google.com/workspace/drive/api/guides/delete (section "Use the fields parameter") · https://developers.google.com/workspace/drive/api/guides/performance
- **Paging.** [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/list)
  - `pageSize` is capped at 1000. If omitted, shared drives return at most 100, and the doc says non-shared drives return "the entire list". https://developers.google.com/workspace/drive/api/reference/rest/v3/files/list
  - Loop until `nextPageToken` is absent. https://developers.google.com/workspace/drive/api/guides/search-files
- **Stable IDs; names are not keys.** [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `name` "isn't necessarily unique within a folder". https://developers.google.com/workspace/drive/api/reference/rest/v3/files
  - A file has exactly one parent, and multiple parents are not supported. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
  - Shortcuts (`application/vnd.google-apps.shortcut`, with `shortcutDetails.targetId`) stand in for multi-parent placement. https://developers.google.com/workspace/drive/api/guides/shortcuts
- **Folders** are files with MIME type `application/vnd.google-apps.folder`. https://developers.google.com/workspace/drive/api/guides/folder
- **Moving** uses `files.update` with `addParents` and `removeParents`. https://developers.google.com/workspace/drive/api/reference/rest/v3/files/update
- **Private app metadata.** `appProperties` are key/value pairs private to the requesting app. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
  - **Design:** store our conflict-copy origin (machine plus time) here.

### 1.4 Downloads: full and partial (Range)

- **Blob content:** `files.get?alt=media`. https://developers.google.com/workspace/drive/api/guides/manage-downloads
- **Partial download:** send a `Range` header such as `Range: bytes=500-999`. Partial downloads are not supported while exporting Workspace documents. https://developers.google.com/workspace/drive/api/guides/manage-downloads (section "Partial download")
- **Older revisions:** `revisions.get` also accepts `Range`. https://developers.google.com/workspace/drive/api/guides/manage-downloads
- **Abusive files** are downloadable only by the owner, with `acknowledgeAbuse=true`. Warn the user before setting it. https://developers.google.com/workspace/drive/api/guides/manage-downloads
- **Binary-only routes.** Calling `revisions.get?alt=media` on a Docs-editor file returns `fileNotDownloadable`. https://developers.google.com/workspace/drive/api/guides/handle-errors
- **Design (Must 2):** issue aligned range reads, e.g. 1–8 MiB, from the read-ahead engine against `alt=media`. Verify each 206 response before writing it to the cache.

### 1.5 Google Docs, Sheets and Slides: export

- **Export routes.** Docs-editor files have no binary content. Use `files.export`, or the `exportLinks` field, to convert them. Exported content is limited to 10 MB. https://developers.google.com/workspace/drive/api/guides/manage-downloads · https://developers.google.com/workspace/drive/api/reference/rest/v3/files/export
- **Export formats.** https://developers.google.com/workspace/drive/api/guides/ref-export-formats
  - Documents: docx, odt, rtf, pdf, txt, html, zipped html, epub, md (`text/markdown`) [src](https://developers.google.com/workspace/drive/api/guides/ref-export-formats)
  - Spreadsheets: xlsx, ods, pdf, zipped html, csv and tsv (first sheet only) [src](https://developers.google.com/workspace/drive/api/guides/ref-export-formats)
  - Presentations: pptx, odp, pdf, txt [src](https://developers.google.com/workspace/drive/api/guides/ref-export-formats)
  - Drawings: pdf, jpg, png, svg [src](https://developers.google.com/workspace/drive/api/guides/ref-export-formats)
  - Apps Script: json [src](https://developers.google.com/workspace/drive/api/guides/ref-export-formats)
- **Vids files** cannot be exported. They return `fileNotExportable`. https://developers.google.com/workspace/drive/api/guides/ref-export-formats
- **Size field.** `size` is populated for blobs and Workspace editor files, but not for shortcuts or folders. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
- **Design:** show Docs-editor files as read-only `.gdoc`-style stubs (a small file holding `webViewLink`), or as on-demand exports (e.g. `.docx`) whose size is unknown until exported. Never write back to them.

### 1.6 Uploads: simple, multipart, resumable

- **Upload types:** [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - `uploadType=media` and `multipart` are for files of 5 MB or less. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - `resumable` is recommended for larger files or unreliable networks. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)

  https://developers.google.com/workspace/drive/api/guides/manage-uploads
- **Starting a session.** POST `.../upload/drive/v3/files?uploadType=resumable`, optionally with `X-Upload-Content-Length`. The `Location` header returns the session URI. https://developers.google.com/workspace/drive/api/guides/manage-uploads
- **Session lifetime.** "A resumable session URI expires after one week." https://developers.google.com/workspace/drive/api/guides/manage-uploads
- **Chunk rules.** [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - Each chunk must be a multiple of 256 KiB (256 × 1024 bytes), except the final chunk. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - Keep chunks as large as possible. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - Send `Content-Range: bytes a-b/total` with each chunk. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - A 308 "Resume Incomplete" response means the chunk was accepted. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)

  https://developers.google.com/workspace/drive/api/guides/manage-uploads
- **Resuming.** [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - To ask for status, send an empty PUT with `Content-Range: bytes */total`, or `*/*` if the size is unknown. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - A 308 carries a `Range` header saying how many bytes the server has. No `Range` header means none. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - 200 or 201 means the upload is complete. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - 404 means the session expired, so restart from zero. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
  - Resume after any 5xx. [src](https://developers.google.com/workspace/drive/api/guides/manage-uploads)

  https://developers.google.com/workspace/drive/api/guides/manage-uploads
- **Overwriting an existing file.** Updates go through `files.update` on the same upload endpoint. https://developers.google.com/workspace/drive/api/reference/rest/v3/files/update
  - UNVERIFIED: the exact semantics of resumable *update*, beyond the update reference page.
- **Limits.** [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - Maximum file size is 5 TB. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - 750 GB per day across My Drive and shared drives, stated for Google Workspace users. [src](https://developers.google.com/workspace/drive/api/guides/limits)

  https://developers.google.com/workspace/drive/api/guides/limits

  UNVERIFIED: whether the 750 GB per day cap applies identically to consumer (gmail.com) accounts.
- **Design (Must 5):**
  - Persist the session URI, the local staged-file path and the confirmed offset in the upload queue's database. *(Design)*
  - On wake or reconnect, query the status and continue. *(Design)*
  - Use 8–32 MiB chunks, which are multiples of 256 KiB. *(Design)*

### 1.7 Remote change detection

- **Start token.** Get one with `changes.getStartPageToken` and store it. https://developers.google.com/workspace/drive/api/guides/manage-changes
- **Reading changes.** `changes.list(pageToken=…)` returns changes in chronological order. https://developers.google.com/workspace/drive/api/guides/manage-changes
  - Follow `nextPageToken` until the response has `newStartPageToken`, then save that for next time. [src](https://developers.google.com/workspace/drive/api/guides/manage-changes)
  - `includeRemoved` adds removal entries (deletion or loss of access). [src](https://developers.google.com/workspace/drive/api/guides/manage-changes)
  - `restrictToMyDrive` limits the feed to the My Drive hierarchy. [src](https://developers.google.com/workspace/drive/api/guides/manage-changes)
  - `pageSize` defaults to 100, with a maximum of 1000. [src](https://developers.google.com/workspace/drive/api/guides/manage-changes)

  https://developers.google.com/workspace/drive/api/reference/rest/v3/changes/list
- **Push notifications need a server.** `changes.watch` sends notifications to an HTTPS webhook with a valid SSL certificate. Notifications carry no change details, so you still poll. https://developers.google.com/workspace/drive/api/guides/push · https://developers.google.com/workspace/drive/api/guides/manage-changes
  - **Design:** we have no backend (Must 10), so poll `changes.list`. Poll every 30–60 s while mounted and active, and back off when idle.
- **Cost.** `changes.list` costs 100 quota units per call, and `getStartPageToken` costs 5. https://developers.google.com/workspace/drive/api/guides/limits

### 1.8 Trash semantics

- **Trash.** Trashed files are auto-deleted after 30 days and can be restored before then. Only the owner can trash a file. Non-owners get `insufficientFilePermissions`. https://developers.google.com/workspace/drive/api/guides/delete
- **Restore and empty.** [src](https://developers.google.com/workspace/drive/api/guides/delete)
  - Restore by setting `trashed=false`, or with `untrash` in older API versions. [src](https://developers.google.com/workspace/drive/api/guides/delete)
  - `files.emptyTrash` empties the trash. [src](https://developers.google.com/workspace/drive/api/guides/delete)
  - `files.delete` deletes permanently, skipping the trash. [src](https://developers.google.com/workspace/drive/api/guides/delete)

  https://developers.google.com/workspace/drive/api/guides/delete
- **Trash state fields.** `trashed` is true when the file was trashed explicitly or through a trashed parent. `explicitlyTrashed` is true only for the explicit case. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
- **Design (Should 9):** map a Finder delete to `files.update {trashed:true}`. Never call `files.delete` from the file system path.

### 1.9 Metadata for cache validation

- **Checksums.** [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `md5Checksum` exists only for files with binary content in Drive. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `sha1Checksum` and `sha256Checksum` are populated when available, and never for Docs-editor files or shortcuts. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)

  https://developers.google.com/workspace/drive/api/reference/rest/v3/files
- **Version fields.** [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `headRevisionId` is currently available only for binary files. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `version` is a monotonically increasing number that reflects every server change. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `modifiedTime` uses RFC 3339. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - `size` is an int64 string. [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)

  https://developers.google.com/workspace/drive/api/reference/rest/v3/files
- **Design: the cache key** is `(fileId, headRevisionId or md5Checksum)`. When `version` changes but the checksum is unchanged, the content is intact and only metadata changed.

### 1.10 Quotas, rate limits and backoff

- **Quota units.** [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - 1,000,000 units per minute per project. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - 325,000 units per minute per user per project. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - A 1 TiB-per-day egress quota is defined but "not yet enforced". [src](https://developers.google.com/workspace/drive/api/guides/limits)

  https://developers.google.com/workspace/drive/api/guides/limits
- **Per-method costs.** [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - reads (`files.get` without media): 5 [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - list calls (`files.list`, `changes.list`): 100 [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - edits (create, update, trash, delete): 50 [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - downloads (`files.get?alt=media`, export): 200 [src](https://developers.google.com/workspace/drive/api/guides/limits)

  https://developers.google.com/workspace/drive/api/guides/limits
- **2026 policy change.** "As of May 1, 2026" the Drive API has updated quotas and two tiers. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - The Standard Tier is free and never produces charges. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - From April 1, 2027, unenrolled projects revert to Standard Tier limits and excess requests are throttled. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - The Scaled Tier is billed. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - Within per-minute quotas there is no daily request cap. [src](https://developers.google.com/workspace/drive/api/guides/limits)

  https://developers.google.com/workspace/drive/api/guides/limits

  UNVERIFIED: whether the Standard Tier REST limits equal the per-minute figures above. The page lists those figures under "Drive API quotas" without restating them per tier.
- **Note for Could 4 (local MCP server).** The same page says that from February 1, 2027, "AI agents or similar access tools calling Google Workspace data must use Google Workspace MCP servers or the Google Workspace CLI". https://developers.google.com/workspace/drive/api/guides/limits
  - **Design:** an MCP server of ours that reads only the *mounted local folder* never calls Google directly. We still need to re-check this policy before building Could 4.
- **Errors and backoff.** [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - Exceeding quota returns `403 userRateLimitExceeded`. The backend may also return `429 rateLimitExceeded`. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - Retry 429 and 5xx (500, 502, 503, 504) with exponential backoff. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - The wait is `min(2^n + random_ms, maximum_backoff)`, with jitter of at most 1000 ms and a maximum backoff of 32 or 64 s. [src](https://developers.google.com/workspace/drive/api/guides/limits)
  - Rejected requests still count toward per-minute quotas. [src](https://developers.google.com/workspace/drive/api/guides/limits)

  https://developers.google.com/workspace/drive/api/guides/limits · https://developers.google.com/workspace/drive/api/guides/handle-errors
- **Errors worth surfacing in the menu bar (Must 8):** https://developers.google.com/workspace/drive/api/guides/handle-errors
  - `storageQuotaExceeded` [src](https://developers.google.com/workspace/drive/api/guides/handle-errors)
  - `numChildrenInNonRootLimitExceeded` (500,000 items per folder) [src](https://developers.google.com/workspace/drive/api/guides/handle-errors)
  - `activeItemCreationLimitExceeded` (500 million items per account) [src](https://developers.google.com/workspace/drive/api/guides/handle-errors)
  - `appNotAuthorizedToFile` (common with `drive.file`) [src](https://developers.google.com/workspace/drive/api/guides/handle-errors)
  - On a 401, refresh the token and retry once. [src](https://developers.google.com/workspace/drive/api/guides/handle-errors)
- **Performance.** Use gzip (`Accept-Encoding: gzip` plus a user agent containing "gzip") and partial responses via `fields`. https://developers.google.com/workspace/drive/api/guides/performance

---

## 2. Dropbox API v2

The JavaScript-rendered pages on dropbox.com/developers redirect to docs.dropboxapi.com, which also serves Markdown (append `.md`). The facts below come from docs.dropboxapi.com, developers.dropbox.com and Dropbox's official spec repository at https://github.com/dropbox/dropbox-api-spec.

### 2.1 OAuth with PKCE and offline access

- **Authorize URL.** `https://www.dropbox.com/oauth2/authorize?client_id=<APP_KEY>&response_type=code&code_challenge=…&code_challenge_method=S256&token_access_type=offline&state=…`. PKCE is the recommended flow for public clients. https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization
- **PKCE parameters.** `code_challenge` and `code_verifier` must each be 43–128 characters. `S256` is recommended. https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization · https://developers.dropbox.com/oauth-guide
- **Token endpoint.** POST `https://api.dropboxapi.com/oauth2/token`.
  - Exchange: `grant_type=authorization_code`, `code`, `code_verifier`, `client_id`, `redirect_uri`. No secret. [src](https://api.dropboxapi.com/oauth2/token)
  - Refresh: `grant_type=refresh_token`, `refresh_token`, `client_id`. [src](https://api.dropboxapi.com/oauth2/token)

  https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization
- **Token lifetimes.** [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)
  - `token_access_type=offline` returns a short-lived access token (lifetime in `expires_in`) plus a long-lived refresh token that "won't expire automatically". [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)
  - The default is `online`, which returns no refresh token. [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)

  https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization · https://developers.dropbox.com/oauth-guide
- **Revocation.** Revoke with `/2/auth/token/revoke`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/auth/token-revoke
- **Public-client toggle.** PKCE and the implicit grant share the "Allow public clients" toggle in the app's OAuth 2 settings. https://developers.dropbox.com/oauth-guide
- **Redirect URIs.** [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)
  - The URI must exactly match one registered in the App Console, "even 'localhost' must be listed". [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)
  - All redirect URIs must be HTTPS except localhost. [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)
  - The redirect is optional with the code flow. Without one, Dropbox displays the code for the user to paste. [src](https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization)

  https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization

  UNVERIFIED: whether Dropbox ignores the port for loopback redirects, as RFC 8252 §7.3 asks. **Design:** register one fixed loopback URI, e.g. `http://127.0.0.1:53682/dropbox`, and keep the paste-code fallback.
- **Browser requirement.** Show the authorize page in the system browser, not a web view. https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization

### 2.2 App folder vs Full Dropbox

- **App folder** gives access only to `/Apps/<app name>/`. **Full Dropbox** gives access to the whole account. Both are chosen at app creation, together with scopes such as `files.metadata.read`, `files.content.read` and `files.content.write`. https://developers.dropbox.com/oauth-guide · https://www.dropbox.com/developers/reference/developer-guide
- **Paths are relative to the app's root.** That is the app folder or the account root, depending on access type. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats
- **Development status.** A new app links only the owner's account and can add up to 500 development users. After 50 linked users you must apply for production within two weeks. A personal app can stay in development indefinitely. https://www.dropbox.com/developers/reference/developer-guide
- **Design (Should 1):** use App folder for least privilege, or Full Dropbox for "all my files". This is the owner's choice at app-creation time and cannot be switched later. UNVERIFIED: whether the access type can be changed after creation. The developer guide does not say.

### 2.3 Paths, IDs and case

- **Path syntax.** The root is `""`. Other paths start with `/` and must not end with one. Every item also has a case-sensitive `id:` identifier that can be used in place of a path. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats
- **Case.** Paths are case-insensitive but case-preserving. Use `name` for the correct case, because `path_display` may be correct only in its last component. Case-only changes are not reported by `list_folder/continue`. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats · https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **No case-only rename.** "We do not currently support case-only renaming." https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/move-v-2
- **Path length.** Keep paths under 260 characters. Some characters cause sync problems on Windows. https://help.dropbox.com/organize/file-names

### 2.4 Listing, cursors and longpoll

- **Listing.** `files/list_folder` takes `path`, `recursive` and `limit` (1–2000, approximate). Then call `files/list_folder/continue` with the cursor while `has_more` is true. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder
- **Keeping local state in sync.** With `recursive=true`, the spec's rules are: [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - FileMetadata: replace whatever is at the path, including its children. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - FolderMetadata: replace the entry but keep its children. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - DeletedMetadata: remove the path and its subtree. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)

  https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **Concurrent identical calls.** These may return a RateLimitError. Retry only after the previous call finishes. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **Cursor without a listing.** `list_folder/get_latest_cursor` returns a cursor without listing the contents. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder-get-latest-cursor
- **Longpoll.** `https://notify.dropboxapi.com/2/files/list_folder/longpoll` takes `cursor` and `timeout` (30–480 s; Dropbox adds up to 90 s of jitter). https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder-longpoll
  - It returns `changes: true/false` and, optionally, `backoff` seconds to wait. [src](https://notify.dropboxapi.com/2/files/list_folder/longpoll)
  - A `reset` error means the cursor is invalid, so call `list_folder` again. [src](https://notify.dropboxapi.com/2/files/list_folder/longpoll)
  - Dropbox recommends longpoll over rapid polling for client apps. https://developers.dropbox.com/detecting-changes-guide
- **Design (Must 6):** keep one recursive cursor per account, hold a longpoll open, and call `/continue` when it fires. On `reset`, run a full re-list and diff.

### 2.5 Metadata and content hash

- **FileMetadata fields.** `id`, `name`, `path_lower`, `path_display`, `client_modified`, `server_modified`, `rev`, `size`, `content_hash`, `is_downloadable` and `symlink_info`. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **content_hash algorithm.** Split the file into 4 MiB (4,194,304-byte) blocks, SHA-256 each block, concatenate the binary digests, SHA-256 the result and hex-encode it. An empty file hashes the empty string. https://www.dropbox.com/developers/reference/content-hash
- **Change detection.** Use `rev`, `server_modified` and `content_hash` to decide whether to download or upload again. https://developers.dropbox.com/dbx-performance-guide
- **Design:** the cache key is `(id, rev)`. Validate a full download with `content_hash`. We can compute the hash locally before upload to skip unchanged files.

### 2.6 Downloads and Range

- **Download.** `files/download` on `content.dropboxapi.com`. The path can be a path, `id:` or `rev:`. Non-downloadable files (e.g. Google Docs inside Dropbox) need `files/export`. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/download
- **Range.** Content-download endpoints support HTTP GET, ETag caching (`If-None-Match`) and HTTP range requests. [src](https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats)
  - Only a single range per request: `bytes=0-1023`, `bytes=1024-` or `bytes=-1024`. [src](https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats)
  - The reply is `206` with `Content-Range`, or `416` for an unsatisfiable range. [src](https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats)
  - A `200` reply means the server ignored the range, so check the status before appending. [src](https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats)

  https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats

### 2.7 Uploads and upload sessions

- **Single-request upload.** `files/upload` is for files under 150 MiB. Above that, use upload sessions. https://developers.dropbox.com/dbx-performance-guide · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload
- **Session flow.** `upload_session/start`, then `upload_session/append:2` (cursor = session_id + offset, with `close` on the last one), then `upload_session/finish` with a CommitInfo. Each request carries at most 150 MiB. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start
- **Session lifetime and maximum size:** [src](https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start)
  - The current docs say a session lasts **7 days** and a file can be up to 2^41 − 2^22 bytes (about 2 TiB). https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start
  - The spec repo still says **48 hours** and **350 GB**. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
  - UNVERIFIED which is current. **Design:** plan for 48 hours.
- **Resume after a network error.** `incorrect_offset` returns `correct_offset`, so continue from there. `not_found` means the session expired, so restart. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **Concurrent sessions.** [src](https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start)
  - `session_type=concurrent` allows parallel appends. [src](https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start)
  - Each append must be a multiple of 4,194,304 bytes, except the closing append. [src](https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start)
  - No data may be sent in start or finish. [src](https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start)

  https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start
- **Chunk size advice.** Use multiples of 4 MB for chunks. https://developers.dropbox.com/dbx-performance-guide
- **Write conflicts.** [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - `WriteMode` is `add`, `overwrite` or `update(rev)`. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - On conflict, `update` autorenames to "… (conflicted copy)". [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - `strict_conflict` forces the conflict check. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)
  - Files with identical contents are not rewritten. [src](https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone)

  https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
  - **Design (Should 8):** upload with `update(<rev we last saw>)` and `autorename=false`. On conflict, upload under our own conflict-copy name (machine plus time).
- **Batching.** Uploading many files in parallel can return `429 too_many_write_operations` (namespace lock contention). Use `upload_session/finish_batch` with at most 1,000 entries. https://developers.dropbox.com/dbx-performance-guide

### 2.8 Move, rename and delete

- **Move.** `files/move:2` takes `from_path`, `to_path`, `autorename` and `allow_ownership_transfer`. Folders move with all their contents. Case-only renames are not supported. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/move-v-2
- **Delete.** `files/delete:2` deletes a file or a folder recursively. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/delete-v-2
  - Deleted items can be restored within a period set by plan: 30 days on Basic, Plus and Family; 180 or 365 days on business tiers. https://help.dropbox.com/delete-restore/recover-deleted-files-folders
  - `permanently_delete` exists only for Business apps. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
- **Create a folder:** `files/create_folder:2`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/create-folder-v-2

### 2.9 Rate limits

- **Limits are per authorization** (per linked user). Exact numbers are not published. https://developers.dropbox.com/dbx-performance-guide
- **429 handling.** [src](https://developers.dropbox.com/dbx-performance-guide)
  - A 429 has reason `too_many_requests` and always includes `Retry-After` in seconds. [src](https://developers.dropbox.com/dbx-performance-guide)
  - Rate-limited requests themselves count toward the limit. [src](https://developers.dropbox.com/dbx-performance-guide)
  - `too_many_write_operations` comes with `Retry-After: 0`, meaning retry immediately. [src](https://developers.dropbox.com/dbx-performance-guide)

  https://developers.dropbox.com/dbx-performance-guide
- **Design:** honour `Retry-After` exactly. Use a per-account token bucket and serialize writes per namespace.

---

## 3. SFTP

### 3.1 Protocol baseline

- **Version.** OpenSSH's sftp-server speaks protocol version 3, as defined in draft-ietf-secsh-filexfer-02. It announces extensions in `SSH_FXP_VERSION`, and clients must check the extension version before using one. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.2) · https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02
- **Attributes (v3)** are size, uid/gid, permissions, atime/mtime and extended pairs. There is no ctime or birth time. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§5)
- **Range reads.** `SSH_FXP_READ(handle, offset, len)` reads up to `len` bytes. For regular files it returns the requested count or up to EOF. EOF before any data returns `SSH_FX_EOF`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.4)
  - Pipelining is allowed: servers must preserve the order of overlapping requests to the same file, and may parallelize non-overlapping ones. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.1)
- **Server limits.** `limits@openssh.com` reports max packet, read and write lengths and max open handles. Servers should allow reads of at least 32768 bytes, and may sever clients that exceed the limits. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.8)
- **Rename and atomicity.** [src](https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02)
  - v3 `SSH_FXP_RENAME` "is an error if there already exists a file with the name specified by newpath". It may also fail across file systems. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.5)
  - `posix-rename@openssh.com` performs POSIX `rename(2)`, which atomically replaces the target. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.3)
  - **Design:** for a safe overwrite, write `name.flashdrive-tmp`, then `fsync@openssh.com`, then `posix-rename` over the target. If the server lacks posix-rename, fall back to removing the target and renaming. That fallback is not atomic, so record it as a risk.
- **Durability.** `fsync@openssh.com` calls fsync(2) on an open handle. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.6)
- **Disk usage.** `statvfs@openssh.com` reports free space, which feeds Should 7. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.4)
- **Symlinks.** OpenSSH reverses the `SSH_FXP_SYMLINK` arguments: send targetpath, then linkpath. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.1)
- **No change feed.** The v3 message list has no notification mechanism. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§3)
  - **Design:** re-stat open directories on a timer (e.g. 30 s when Finder is showing them) and compare mtime and size.

### 3.2 Authentication modes

- **SSH user authentication methods:** [src](https://www.rfc-editor.org/rfc/rfc4252)
  - `publickey`, `password` and `hostbased` (RFC 4252 §7–9). https://www.rfc-editor.org/rfc/rfc4252
  - `keyboard-interactive` (RFC 4256), which covers OTP and 2FA prompts. https://www.rfc-editor.org/rfc/rfc4256
- **Host key checking.** RFC 4251 permits accepting a host key unchecked on first connect and then saving it (trust on first use). It says to verify fingerprints out of band, and that implementations SHOULD offer an option not to accept unknown host keys. https://www.rfc-editor.org/rfc/rfc4251 (§4.1)
  - **Design:** show the SHA-256 fingerprint on first connect, store it, and refuse on mismatch. Never use an "accept anything" validator.

### 3.3 Candidate Swift libraries (permissive licences)

| Library | Licence | SFTP client | Notes | Source |
|---|---|---|---|---|
| Citadel (orlandos-nl) | MIT | Yes | Built on SwiftNIO SSH. Offers `openSFTP`, `listDirectory`, `getAttributes`, `openFile`, `rename`, `remove`, `rmdir`, `createDirectory`, and `SFTPFile.read(from:length:)` / `write(_:at:)` for offset I/O. Parses OpenSSH RSA keys and can add legacy algorithms. | https://github.com/orlandos-nl/Citadel · https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPClient.swift · https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPFile.swift |
| SwiftNIO SSH (Apple) | Apache-2.0 | No (transport only) | Ed25519 and ECDSA P-256/384/521 only, AES-GCM, x25519, password and public-key auth. No RSA keys in the core. | https://github.com/apple/swift-nio-ssh |
| Shout (jakeheis) | MIT | Yes, but basic (upload and download of whole files) | Wraps libssh2, which must be installed separately. Last pushed in 2024. | https://github.com/jakeheis/Shout |
| NMSSH | MIT | Yes | Objective-C wrapper around libssh2. Last pushed in 2024. | https://github.com/NMSSH/NMSSH |

- **Citadel gaps.** [src](https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPClient.swift)
  - `SFTPClient.rename` sends plain `SSH_FXP_RENAME`, and I found no `posix-rename@openssh.com` or `fsync@openssh.com` helper. https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPClient.swift
  - UNVERIFIED: whether Citadel exposes a generic `SSH_FXP_EXTENDED` hook for adding these ourselves. Only `SFTPClient.swift` and `SFTPFile.swift` were inspected.
  - UNVERIFIED: whether Citadel supports keyboard-interactive auth or ssh-agent.
- **Design: recommendation.** Use Citadel (MIT, pure Swift, async/await, offset reads and writes). Budget a small patch, or a wrapper, that adds posix-rename, fsync, statvfs and limits as EXTENDED requests. Pin the version.

---

## 4. Mapping file system operations onto each backend

"FS op" means the generic operations our FSKit-style volume must serve. UNVERIFIED: exact FSKit method names. Those belong to the FSKit research doc, not this one.

| FS op | Google Drive v3 | Dropbox v2 | SFTP v3 (OpenSSH) |
|---|---|---|---|
| lookup(parent, name) | Use our local index. Otherwise `files.list q="'<pid>' in parents and name='<n>' and trashed=false"` (search-files). May return **more than one** match. https://developers.google.com/workspace/drive/api/guides/search-files | `get_metadata(path)`, matching case-insensitively. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/get-metadata | `LSTAT`/`STAT(path)`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.8) |
| enumerate dir | `files.list` with `'<id>' in parents`, paged up to 1000. https://developers.google.com/workspace/drive/api/reference/rest/v3/files/list | `list_folder` and `/continue` (limit ≤ 2000). https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder | `OPENDIR`, then `READDIR` until EOF, then `CLOSE`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.7) |
| get attributes | `files.get?fields=…` (5 units). https://developers.google.com/workspace/drive/api/guides/limits | `get_metadata`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/get-metadata | `STAT`/`FSTAT`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.8) |
| read range | `files.get?alt=media` with `Range`. https://developers.google.com/workspace/drive/api/guides/manage-downloads | `download` with a single `Range`. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats | `READ(handle, offset, len)`, pipelined. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.4) |
| create file | `files.create` (metadata only, or with media). https://developers.google.com/workspace/drive/api/guides/manage-uploads | No empty-create route. Upload 0 bytes with `upload` (mode `add`). https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload | `OPEN` with `CREAT\|EXCL`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.3) |
| mkdir | `files.create` with the folder MIME type. https://developers.google.com/workspace/drive/api/guides/folder | `create_folder:2`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/create-folder-v-2 | `MKDIR`. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.6) |
| write + flush | Stage locally, then a resumable upload (`files.update` for an existing ID) on close or fsync. https://developers.google.com/workspace/drive/api/guides/manage-uploads | Stage locally, then `upload` (< 150 MiB) or a session with `update(rev)`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/upload-session-start | `WRITE(handle, offset)` in place, or a temp file + `fsync@` + `posix-rename@`. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL |
| rename / move | `files.update` with `name`, and `addParents`/`removeParents` to move. https://developers.google.com/workspace/drive/api/reference/rest/v3/files/update | `move:2`. Case-only renames need two hops. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/move-v-2 | `posix-rename@` if advertised, otherwise `RENAME` (fails if the target exists). https://github.com/openssh/openssh-portable/blob/master/PROTOCOL |
| delete | `files.update {trashed:true}`, recoverable for 30 days. https://developers.google.com/workspace/drive/api/guides/delete | `delete:2`, recoverable for 30 to 365 days. https://help.dropbox.com/delete-restore/recover-deleted-files-folders | `REMOVE`/`RMDIR`. Permanent, with no trash. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.5, §6.6) |
| change detection | Poll `changes.list` with a saved token. https://developers.google.com/workspace/drive/api/guides/manage-changes | `list_folder/longpoll` + `/continue`. https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/list-folder-longpoll | None. Timed re-stat or re-list. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 |
| free space | `about.get` storageQuota (UNVERIFIED: field names not checked in this pass) | `users/get_space_usage` (UNVERIFIED: not checked in this pass) | `statvfs@openssh.com`. https://github.com/openssh/openssh-portable/blob/master/PROTOCOL (§4.4) |

### 4.1 Mismatches to design around

- **Duplicate names in Drive.** Two children of one folder can share a name. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
  - **Design:** show the oldest by `createdTime` under its real name, and the others as `name (2).ext` and so on, with a stable suffix recorded in our index.
  - **Design:** renaming a suffixed entry renames the real Drive file.
- **Single parent and shortcuts in Drive.** A file has one parent, and shortcuts point elsewhere. https://developers.google.com/workspace/drive/api/reference/rest/v3/files · https://developers.google.com/workspace/drive/api/guides/shortcuts
  - **Design:** present shortcuts as symlinks, or as read-only aliases, to avoid cycles.
- **Docs-editor files have no bytes.** They have no `md5Checksum` and cannot be range-read, and exports are capped at 10 MB. https://developers.google.com/workspace/drive/api/guides/manage-downloads
  - **Design:** handle them as stubs; see §1.5.
- **Case-insensitivity in Dropbox.** `Foo` and `foo` are the same path, and a case-only move is rejected. https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/request-response-formats · https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/move-v-2
  - **Design:** mount the Dropbox volume as case-insensitive. Implement a case-only rename as two moves, `a` to `a.__fdtmp__` and then to `A`, and accept that it is non-atomic.
- **No POSIX modes, owners or symlinks on Drive or Dropbox.** Neither API documents mode bits or uid/gid. Dropbox exposes symlinks it already has as `symlink_info`. UNVERIFIED: I found no route in files.stone that creates one. https://developers.google.com/workspace/drive/api/reference/rest/v3/files · https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
  - **Design (Should 10):** synthesize 0644 and 0755 permissions owned by the mounting user. Accept chmod as a no-op, or keep it in a local overlay. Store symlinks as small marker files only if the owner opts in.
- **Eventual consistency.** Drive says that after bulk trash, restore or delete "it might take time for you to notice the changes". https://developers.google.com/workspace/drive/api/guides/delete
  - **Design:** after our own writes, trust the local index until the change feed echoes the write back, using `version` or `rev` to recognise our own echo.
  - UNVERIFIED: Dropbox read-after-write guarantees. The docs we read state none.
- **mtime.** [src](https://developers.google.com/workspace/drive/api/reference/rest/v3/files)
  - Drive allows setting `modifiedTime`. https://developers.google.com/workspace/drive/api/reference/rest/v3/files
  - Dropbox stores the caller's `client_modified` alongside `server_modified`. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone
  - SFTP sets atime and mtime with SETSTAT. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.9)
- **Rename-over-existing.** Editors save atomically by writing a temp file and renaming it over the target. [src](https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02)
  - Drive: no atomic replace exists. **Design:** emulate it by uploading the new bytes as a new revision of the target ID, then trashing the temp file.
  - Dropbox: `move:2` onto an existing path is a conflict. UNVERIFIED: whether `move:2` can overwrite. The reference shows no overwrite flag. **Design:** same emulation, with `upload` mode `update(rev)` on the target.
  - SFTP: `posix-rename@`. [src](https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02)
- **SFTP has no trash.** `REMOVE` is permanent. https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02 (§6.5)
  - **Design:** offer an opt-in `.flashdrive-trash/` folder on the server for Should 9.

---

## 5. Recommended `StorageBackend` protocol shape (prose, no code)

**Design:** this whole section is our recommendation.

### 5.1 Core data types

| Type | Fields / meaning |
|---|---|
| `ItemID` | Opaque, backend-stable string: Drive fileId, Dropbox `id:…`, SFTP canonical path. Never a display name. |
| `ItemKind` | file, folder, symlink, providerDocument (a Docs-editor file needing export), shortcut |
| `ItemMetadata` | `id`, `parentID`, `name` (backend's true name), `kind`, `size?`, `modified`, `created?`, `contentVersion` (Drive `headRevisionId` or `md5Checksum`, Dropbox `rev`, SFTP `mtime+size`), `contentHash?` with a hash-kind tag (md5, sha256, dropbox-content-hash), `isTrashed`, `isReadOnly`, `posixMode?`, `symlinkTarget?`, `exportFormats?` |
| `ChangeToken` | Opaque cursor: Drive page token, Dropbox cursor, SFTP snapshot generation |
| `ChangeBatch` | list of `Change` (upsert ItemMetadata, or delete ItemID), `newToken`, `isFullResyncRequired` |
| `UploadSession` | `backendSessionRef` (Drive session URI, Dropbox session_id, SFTP temp path), `confirmedOffset`, `createdAt`, `expiresAt` (Drive 1 week, Dropbox 48 h conservative, SFTP none), `chunkGranularity` (Drive 256 KiB, Dropbox concurrent 4 MiB, SFTP server max-write) |
| `BackendCapabilities` | `pathCaseSensitive`, `supportsDuplicateNames`, `supportsAtomicReplace`, `supportsServerTrash`, `supportsRangeRead`, `supportsPushChanges` (longpoll), `maxRangeLength?`, `maxSingleUpload` |
| `BackendError` | `notFound`, `conflict(currentVersion)`, `rateLimited(retryAfter)`, `quotaExceeded`, `authExpired`, `authRevoked`, `transient`, `permissionDenied`, `unsupported` |

### 5.2 Methods (all async, all cancellable)

| Method | Purpose |
|---|---|
| `capabilities` | Static facts above; the FS layer branches on these, not on backend type |
| `rootID()` | Root of the mount: Drive `root` or a chosen folder ID, Dropbox `""`, SFTP the chosen base path |
| `metadata(of: ItemID)` | get attributes |
| `children(of: ItemID, pageToken?)` | returns a page of `[ItemMetadata]` plus the next page token |
| `lookup(name:, in parent: ItemID)` | returns `[ItemMetadata]`, a list because Drive may return duplicates |
| `read(id:, range:, expectedVersion:)` | returns bytes. Fails with `conflict` if the version changed, so the cache drops stale blocks |
| `createFolder(name:, in:)` / `createFile(name:, in:)` | returns `ItemMetadata` |
| `beginUpload(target: existing ItemID or (parent, name), size:, baseVersion:)` | returns `UploadSession` |
| `uploadChunk(session, offset, bytes)` / `queryUpload(session)` | returns `confirmedOffset`. `queryUpload` is the resume path |
| `finishUpload(session)` | returns `ItemMetadata`, or `conflict` |
| `rename(id, newName)` / `move(id, toParent, newName?)` | returns `ItemMetadata` |
| `replace(target, withStagedFrom: temp ItemID)` | atomic where `supportsAtomicReplace`, emulated otherwise |
| `trash(id)` / `deletePermanently(id)` | the FS layer only ever calls `trash`. Permanent delete is admin-only UI |
| `latestChangeToken()` / `changes(since:)` | pull model |
| `waitForChanges(token, timeout)` | Dropbox longpoll. Drive and SFTP return after a sleep, so the poll interval stays the backend's choice |
| `exportDocument(id, format)` | Drive only, otherwise `unsupported` |
| `spaceUsage()` | for Should 7 |

**Design rules:**
- The file system layer owns the path-to-ItemID index and the duplicate-name and case policy. Backends never see display paths.
- Each backend owns retry and backoff internally (Drive exponential with jitter, Dropbox `Retry-After`). Each surfaces only `rateLimited` once it gives up, so the menu bar can show it.
- Every backend instance is per account, which supports Should 2 (multiple accounts).

---

## 6. Token storage in the macOS Keychain

- **Data protection keychain.** Set `kSecUseDataProtectionKeychain = true` on every query, so items behave like iOS keychain items (access groups rather than ACLs). Apple "highly recommends" this for all keychain operations. https://developer.apple.com/documentation/security/ksecusedataprotectionkeychain
- **Accessibility.** Use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Apple recommends it for items that background processes need. It is readable after the first unlock until restart, and it does not migrate to other devices. https://developer.apple.com/documentation/security/ksecattraccessibleafterfirstunlockthisdeviceonly
- **Sharing with the extension.** Put the app and the file system extension in one keychain access group, a team-prefixed group from the `keychain-access-groups` entitlement, and set `kSecAttrAccessGroup` on creation. An item belongs to exactly one group, and naming a group the app does not belong to is an error. https://developer.apple.com/documentation/security/ksecattraccessgroup · https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps
- **No iCloud sync.** Do not set `kSecAttrSynchronizable`, so tokens stay on this Mac. https://developer.apple.com/documentation/security/ksecattrsynchronizable
- **Item class.** Use `kSecClassGenericPassword`, one item per account. https://developer.apple.com/documentation/security/ksecclassgenericpassword
  - **Design:**
    - service = `<bundle-id>.oauth.<provider>`, account = the provider account ID *(Design)*
    - data = a JSON blob of the refresh token, the last access token and its expiry, the scopes, and the client ID *(Design)*
    - SFTP: store the password, or the private key plus its passphrase, as separate items; host-key fingerprints go in app storage *(Design)*
- **Design: refresh-token handling.**
  - Read the refresh token only in the process that refreshes it (the main app, or the extension if it must work alone). *(Design)*
  - Write the new access token back atomically with `SecItemUpdate`. *(Design)*
  - On `invalid_grant` (Google) or a 401 from refresh (Dropbox), mark the account "needs sign-in" in the menu bar. *(Design)*
  - Google refresh tokens can be invalidated silently once 100 are issued per client, so never mint new ones needlessly. https://developers.google.com/identity/protocols/oauth2
- **Browser sign-in.** `ASWebAuthenticationSession` opens the user's default browser on macOS and routes the callback only to the calling app. Use it with a custom scheme, or open the system browser directly with a loopback listener. https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession
  - UNVERIFIED: whether ASWebAuthenticationSession can complete an `http://127.0.0.1` loopback callback. **Design:** use loopback with NSWorkspace plus a local listener for both Google and Dropbox.

---

## 7. What the human must set up by hand

The agents will not do these steps (no accounts or projects may be created by agents). Use your own Google and Dropbox accounts. Never reuse any other app's client IDs or keys (CLEAN-ROOM.md rule 4).

### 7.1 Google Cloud project and OAuth client (Personal mode)

1. Sign in to the Google Cloud console with the Google account whose Drive you will mount. Personal mode works only for the account that creates it. https://support.google.com/cloud/answer/15544987
2. Open the Personal mode onboarding page at https://console.cloud.google.com/auth/overview/personal (linked from https://support.google.com/cloud/answer/15549945).
3. Create a new Personal mode project. By default it is named `personal-mode-app`; you may rename it, e.g. "FlashDrive Personal". https://support.google.com/cloud/answer/15544987
4. For Application type, choose **Desktop app**. https://support.google.com/cloud/answer/15544987 · https://developers.google.com/identity/protocols/oauth2/native-app
5. Leave "Use this client for an AI-powered agent" unticked, accept the Terms of Service and click Continue. https://support.google.com/cloud/answer/15544987
6. Copy the Client ID and Client secret, or click Download JSON. The full secret is shown only once. https://support.google.com/cloud/answer/15544987
7. Enable the **Google Drive API** for the project in the API Library, if the onboarding did not do it. https://support.google.com/cloud/answer/15544987 · https://developers.google.com/workspace/drive/api/guides/limits
8. Give the client ID (and secret) to FlashDrive's first-run screen, which stores them in the Keychain (§6). Do not commit them to git. **Design:** add a git-ignored `Secrets.xcconfig` or prompt at runtime.
9. Optional, if Personal mode is unavailable (e.g. Workspace restrictions): create an External app in Testing, add yourself as a test user, and accept that Drive tokens then expire every 7 days. https://support.google.com/cloud/answer/15549945
10. If the account is a Google Workspace account, an admin may need to allow the app's Drive scopes. https://support.google.com/cloud/answer/15549945

### 7.2 Dropbox app

1. Sign in at https://www.dropbox.com/developers/apps (the App Console) and click **Create app**. https://developers.dropbox.com/oauth-guide
2. Choose a scoped app and an access type: **App folder** for least privilege, or **Full Dropbox**. Treat this as fixed after creation (UNVERIFIED whether it can change). https://www.dropbox.com/developers/reference/developer-guide
3. Name the app with an original name, e.g. "FlashDrive-<yourname>". With App folder this name becomes `/Apps/<name>/`. https://www.dropbox.com/developers/reference/developer-guide
4. On the **Permissions** tab, tick `files.metadata.read`, `files.content.read` and `files.content.write`, plus `account_info.read` for the account name. Click Submit. These are the scopes the file routes we use declare: list, get_metadata, download, upload, move, delete and create_folder. https://github.com/dropbox/dropbox-api-spec/blob/master/files.stone · https://github.com/dropbox/dropbox-api-spec/blob/master/users.stone · https://developers.dropbox.com/oauth-guide
   - Add `sharing.write` later for share links (Should 5). UNVERIFIED: that exact scope name was not checked in sharing.stone.
5. On the **Settings** tab, under OAuth 2: [src](https://developers.dropbox.com/oauth-guide)
   - Turn on **Allow public clients** (needed for PKCE). [src](https://developers.dropbox.com/oauth-guide)
   - Add a redirect URI that exactly matches what the app will use, e.g. `http://127.0.0.1:53682/dropbox`. [src](https://developers.dropbox.com/oauth-guide)

   https://developers.dropbox.com/oauth-guide · https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization
6. Copy the **App key**. The app secret is not needed with PKCE. https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization
7. Leave the app in development status. It already links your own account, so no production application is needed. https://www.dropbox.com/developers/reference/developer-guide

### 7.3 SFTP server

1. Gather the host, port, user, auth method (key or password) and base path. *(Design)*
2. Get the host-key fingerprint out of band (e.g. `ssh-keygen -lf` on the server's public host key) so first-connect pinning can be checked. https://www.rfc-editor.org/rfc/rfc4251
3. Prefer an Ed25519 key. SwiftNIO SSH has no RSA in its core, although Citadel adds RSA. https://github.com/apple/swift-nio-ssh · https://github.com/orlandos-nl/Citadel

---

## 8. Open questions (all UNVERIFIED)

- Desktop-type Google client with a custom URI scheme on macOS: allowed, or loopback only? (UNVERIFIED)
- Dropbox loopback redirects: is any port accepted, or only the exact registered port? (UNVERIFIED)
- Dropbox upload sessions: 7 days or 48 hours, and about 2 TiB or 350 GB? The live docs and the spec repo disagree. (UNVERIFIED)
- Can `move:2` on Dropbox overwrite an existing target? (UNVERIFIED)
- Do Drive's Standard Tier REST limits after 2027-04-01 equal the per-minute numbers published today? (UNVERIFIED)
- Does the 2027-02-01 Workspace "AI agents must use MCP" rule affect a local MCP server that reads only our mounted folder (Could 4)? (UNVERIFIED)
- Can Citadel send arbitrary `SSH_FXP_EXTENDED` requests, and does it support keyboard-interactive auth? (UNVERIFIED)
- Field names for Drive `about.storageQuota` and Dropbox `users/get_space_usage`. These were not fetched in this pass. (UNVERIFIED)
