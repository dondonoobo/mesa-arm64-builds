# Mesa ARM64 (llvmpipe / Lavapipe) builds

非公式の Mesa llvmpipe / Lavapipe Linux ARM64（aarch64）ビルドです。GitLab の公式 Mesa ソースを GitHub Actions の ARM64 ネイティブランナーでビルドし、Tailscale 経由で 2 台の VPS へ順番にデプロイします。

システムの `/usr` や既存の Mesa / `kisak-mesa` PPA は変更せず、`/opt/mesa-llvmpipe/releases/<build-id>` へ展開して `/opt/mesa-llvmpipe/current` をアトミックに切り替えます。通常は `/usr/local/bin/with-latest-mesa` ラッパー経由でのみ有効になります。

## 動作

- トリガーは `workflow_dispatch` のみ（外部の cron-job.org から毎時起動。`pull_request` では Secrets を参照しない）
- `stable`: 最新の安定版タグ `mesa-X.Y.Z` を対象にし、`main`: `main` ブランチの最新コミットを対象にする
- 前回デプロイ済みの `.mesa-deployed-versions` と対象（channel / source_ref / commit / build_id / `LLVM_MAJOR`）が一致し、`force_build=false` なら数秒でスキップ
- ビルドは `ubuntu-26.04-arm`。`-march=native` / `-mcpu=native` は使わず、Ampere A1 / Neoverse N1 向けに `-mcpu=neoverse-n1` でコンパイル
- LLVM は既定で `22`（Ubuntu 26.04 公式の `llvm-22-dev` / `libllvm22` を使用し、`libLLVM.so.22` へ動的リンク）
- Gallium は `llvmpipe`、Vulkan は `swrast`（Lavapipe）、platforms は `x11,wayland`、`glx=dri`、`egl=enabled`、`glvnd=enabled`、`shared-llvm=enabled` の最小構成
- ビルド後に `ldd` の LLVM リンク・未解決依存、SVE 命令の非混入、ステージングしたパッケージ単体での `eglinfo` / `vulkaninfo` を検証（`LD_DEBUG=libs` でパッケージ内の `libEGL_mesa` / `libgallium` / `libvulkan_lvp` が実際にロードされたことも確認）
- Meson の prefix は固定の `/opt/mesa-llvmpipe/current`、実体は `releases/<build-id>` へ展開。Vulkan ICD JSON は `/opt/mesa-llvmpipe/current/lib/libvulkan_lvp.so`、EGL vendor JSON は相対パス `libEGL_mesa.so.0` を参照するため、パスを焼き込まず `current` シンボリックリンクの切替だけで追従する（パッケージ内の `libgallium-*.so` はラッパーの `LD_LIBRARY_PATH` で解決）
- GitHub Release に `${BUILD_ID}-aarch64.tar.gz`、`SHA256SUMS`、`${BUILD_ID}-build.log.gz` を公開（安定版は `mesa-26.3.2` のようなタグ、`main` は `mesa-main-<sha12>` の prerelease）
- VPS1 → VPS2 の順でデプロイ。両方成功した場合だけ `.mesa-deployed-versions` を更新
- VPS 上で SHA-256、メタデータ、共有ライブラリ依存、SVE 非混入、ラッパー経由のスモークテストを実施し、失敗時は直前リリースへ自動ロールバック
- 現在版と直前版（`current` / `previous`）の 2 世代を保持し、それ以外の古いリリースは削除
- システム Mesa（現状 `kisak-mesa` PPA 由来のパッケージを含む）や `/etc` の設定、xrdp / Xfce、Wine / FEX、Blender、ユーザーデータには自動では触れない

## 初回セットアップ

### 1. GitHub Secrets

既存の Blender / xrdp / Wine 運用と同じ名前を使用します。

- 1 台目: `VPS_HOST`、`VPS_USER`、`VPS_PORT`、`VPS_SSH_KEY`、`VPS_HOST_KEY`
- 2 台目: `VPS2_HOST`、`VPS2_USER`、`VPS2_PORT`、`VPS2_SSH_KEY`、`VPS2_HOST_KEY`
- 共通: `TS_OAUTH_CLIENT_ID`、`TS_OAUTH_SECRET`

`VPS_HOST` / `VPS2_HOST` には各 VPS の Tailscale IPv4 アドレス、`VPS_HOST_KEY` / `VPS2_HOST_KEY` には各 VPS の SSH ホスト公開鍵（`ssh-ed25519 ...`）を設定してください。Tailscale OAuth クライアントには `auth_keys` の Write 権限と `tag:ci` が必要です。`VPS_USER` を省略した場合は `ubuntu`、`VPS_PORT` を省略した場合は `22` として扱われます。

### 2. GitHub Variables

- `LLVM_MAJOR`（任意）: 使用する LLVM のメジャーバージョン。未設定時は `22`
  - `22` を明示設定しても同じです。`23` への切り替えは後述します。

### 3. VPS 側の前提

- Ubuntu 26.04 aarch64、デプロイユーザーがパスワードなしで `sudo` を実行できること
- デプロイ用公開鍵がデプロイユーザーの `~/.ssh/authorized_keys` に登録されていること
- Tailscale 経由で GitHub Actions の `tag:ci` から SSH（`VPS_PORT`）へ接続できること
- Ubuntu の apt リポジトリへ接続でき、`/tmp` と `/opt` にアーカイブ展開の空き容量があること

ランタイム用パッケージはインストールスクリプトが必要なものだけを追加します（`libllvm22`、`mesa-utils`、`vulkan-tools`、不足時のみ `binutils` / `file`）。既存の Mesa や `kisak-mesa` PPA の削除・変更は行いません。既存の Wine / FEX / Blender / xrdp / Xfce やユーザーデータも上書きしません。

### 4. 初回実行

ワークフローが `main` に存在する状態で、Actions から `build-mesa-arm64` を `ref_mode=stable`、`force_build=false` で手動実行します。初回は `.mesa-deployed-versions` がまだ無いため必ずビルド・デプロイされ、両 VPS 成功後に `.mesa-deployed-versions` が作成されます。2 回目以降は変更がなければスキップされます。

```bash
gh workflow run build-mesa.yml --repo dondonoobo/mesa-arm64-builds \
  -f ref_mode=stable -f force_build=false
gh run list --repo dondonoobo/mesa-arm64-builds --workflow build-mesa.yml
```

ビルドを強制再実行する場合:

```bash
gh workflow run build-mesa.yml --repo dondonoobo/mesa-arm64-builds \
  -f ref_mode=stable -f force_build=true
```

`ref_mode=main` を手動実行した場合は `mesa-main-<sha12>` が prerelease としてデプロイ・記録されます。その後、既定の `stable` の定期確認が走ると、状態と一致しないため安定版が再デプロイされます。

## cron-job.org の設定

GitHub の `schedule` は使わず、cron-job.org から GitHub API の `workflow_dispatch` を毎時呼び出します。

- URL: `https://api.github.com/repos/dondonoobo/mesa-arm64-builds/actions/workflows/build-mesa.yml/dispatches`
- HTTP メソッド: `POST`
- ヘッダー:
  - `Authorization: Bearer <Fine-grained PAT>`
  - `Accept: application/vnd.github+json`
  - `X-GitHub-Api-Version: 2022-11-28`
  - `Content-Type: application/json`
- JSON ボディ:

```json
{"ref":"main","inputs":{"force_build":false,"ref_mode":"stable"}}
```

- スケジュール例: 毎時 47 分（既存ジョブと分をずらす場合の例。cron-job.org のタイムゾーン設定に従う）
- 成功時は HTTP `204 No Content` が返ります。

### Fine-grained PAT の最小権限

cron-job.org から `workflow_dispatch` を起動するためだけの PAT です。Release の作成や `.mesa-deployed-versions` のコミットはワークフロー内の `GITHUB_TOKEN`（`contents: write`）が行うため、PAT に Contents の権限は不要です。

- Repository access: `Only select repositories` → `dondonoobo/mesa-arm64-builds` のみ
- Repository permissions:
  - `Actions`: `Read and write`
  - `Metadata`: `Read-only`（必須・自動選択）
  - その他は `No access`
- 有効期限を設定し、更新時は cron-job.org の `Authorization` ヘッダーも更新してください。

PAT や Secrets の値をリポジトリ内のファイル・README・ログへ記載しないでください。

## 手動確認

### ラッパー経由（新しい llvmpipe / Lavapipe）

```bash
with-latest-mesa eglinfo -B -p surfaceless | grep -E 'llvmpipe|Mesa|LLVM'
with-latest-mesa vulkaninfo --summary | grep -E 'llvmpipe|driverInfo|Mesa|LLVM'
```

期待結果の例:

- `eglinfo`: `llvmpipe (LLVM 22.1.2, 128 bits)`、`Mesa 26.3.2 (git-959338a325)`（`kisak` が付かないこと）
- `vulkaninfo`: `driverName = llvmpipe`、`driverInfo = Mesa 26.3.2 (git-959338a325) (LLVM 22.1.2)`

`eglinfo` / `vulkaninfo` をラッパーなしで実行した場合は、従来どおりシステムの Mesa（現状は `kisak-mesa` PPA のパッケージ）が使われ、変更されていないことを確認できます。

### インストール状態

```bash
readlink -f /opt/mesa-llvmpipe/current
readlink -f /opt/mesa-llvmpipe/previous
ls -1 /opt/mesa-llvmpipe/releases
cat /opt/mesa-llvmpipe/current/share/mesa-llvmpipe/BUILD_INFO
```

インストールスクリプトのログには次のような検証結果が出力されます。

- `MESA_LDD_CHECK=PASS`
- `MESA_SVE_CHECK=PASS`
- `MESA_SMOKE=PASS ...`
- `MESA_DEPLOY=PASS ...`

### ラッパーの仕組み

`scripts/with-latest-mesa` は子プロセスにだけ次の環境変数を設定して `exec "$@"` します。既存の `LD_LIBRARY_PATH` は保持したまま先頭に追加します。

- `LD_LIBRARY_PATH=/opt/mesa-llvmpipe/current/lib:...`
- `__EGL_VENDOR_LIBRARY_FILENAMES=/opt/mesa-llvmpipe/current/share/glvnd/egl_vendor.d/50_mesa.json`
- `VK_DRIVER_FILES=/opt/mesa-llvmpipe/current/share/vulkan/icd.d/lvp_icd.aarch64.json`（`VK_ICD_FILENAMES` は解除）
- `__GLX_VENDOR_LIBRARY_NAME=mesa`

`LIBGL_DRIVERS_PATH` は Mesa 24.3 以降廃止されたため設定しません。DRI ドライバはビルド時に埋め込まれた固定 prefix `/opt/mesa-llvmpipe/current/lib/dri` から読み込まれます。

システムの設定ファイルや他のプロセスには影響しません。テスト時は `MESA_LLVMPIPE_ROOT` で別リリースを指定することもできます。

## Blender での利用

Blender をラッパー経由で起動します。Xfce / xrdp のターミナルから実行する例:

```bash
with-latest-mesa blender
# パスを明示する場合
with-latest-mesa /usr/local/bin/blender
```

Blender のデスクトップランチャーで使う場合は、システムの `.desktop` を書き換えず、利用者単位の `~/.local/share/applications/` にコピーして `Exec=` を `with-latest-mesa /usr/local/bin/blender %F` のように変更してください。Blender の起動後、`ヘルプ > システム情報を保存` などで llvmpipe / 新しい Mesa バージョンが使われているか確認できます。

Wine / FEX や既存の Blender 設定・ユーザーデータは変更されません。

## LLVM_MAJOR を 23 に切り替える場合

1. GitHub リポジトリの Variables で `LLVM_MAJOR` を `23` に変更します。
2. 次回の定期確認（または手動実行）では、`.mesa-deployed-versions` の `llvm_major=22` と一致しないため自動的に再ビルド・再デプロイされます。`force_build=true` でも強制できます。
3. ビルドは `/usr/bin/llvm-config-23` と `llvm-23-dev` を使い、`libLLVM.so.23` へリンクしていることを検証します。VPS 側では `libllvm23` を追加インストールしてからスモークテストを行います。

注意点:

- 現在のワークフローは追加の apt リポジトリを設定せず、ランナー / VPS の標準 apt ソースにある `llvm-23-dev` / `libllvm23` を前提としています。Ubuntu 26.04 の標準リポジトリに 23 が無い場合は、先に `apt-cache policy llvm-23-dev libllvm23` で確認し、必要ならワークフローと VPS の apt ソース設定（例: `apt.llvm.org`）を別途追加してください。
- Mesa 側の全バイナリが同じ LLVM メジャーにリンクされている必要があります。ビルド時のリンク検査や VPS のスモークテストに失敗した場合はデプロイされず、`current` は直前の正常版のままです（自動ロールバック）。
- `LLVM_MAJOR` を `22` に戻すと、状態不一致により次回自動で 22 向けに再ビルド・再デプロイされます。
- 安定版タグが同じまま LLVM だけ変更した場合、Release タグとアセット名は同じで、成果物と Release 本文が上書き更新されます。

## kisak-mesa PPA を Ubuntu 公式へ戻す手順（手動・任意）

このリポジトリのワークフローやインストールスクリプトは `ppa-purge` の実行、PPA の削除、`/etc/apt` の変更を自動では行いません。VPS に `ppa:kisak/kisak-mesa` が残っていても、本パッケージは `/opt/mesa-llvmpipe` 配下で独立して動作します。

Ubuntu 26.04 公式パッケージ（執筆時点では Mesa 26.2.4 + LLVM 22.1.2）へ戻したい場合のみ、影響を確認したうえで手動で実行してください。

```bash
# 現在の状態と PPA の有無を確認
apt-cache policy libgl1-mesa-dri mesa-libgallium libegl-mesa0 libglx-mesa0 mesa-vulkan-drivers
grep -R -n kisak /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null || true

# ダウングレードを伴う破壊的操作。実行前に内容を確認すること
sudo apt-get update
sudo apt-get install -y ppa-purge
sudo ppa-purge ppa:kisak/kisak-mesa
```

- `ppa-purge` は PPA を無効化・削除し、パッケージを公式リポジトリの版へダウングレードします。
- Xorg / xrdp セッションが動作中の場合、影響を避けるため SSH から実行し、必要に応じてログアウト / 再接続してください。実行後は RDP ログインと `eglinfo` / `vulkaninfo`（ラッパーなし・あり両方）を確認してください。
- `/opt/mesa-llvmpipe` と `with-latest-mesa` は PPA 削除の影響を受けません。公式 Mesa も LLVM 22 系を使うため `libllvm22` はそのまま利用されます。

## ロールバック・完全アンインストール

### 自動ロールバック

デプロイ時に次のいずれかが失敗すると、`current` とラッパーを直前の状態へ戻し、失敗したリリースを削除します。

- アーカイブの SHA-256 不一致やメタデータ不一致
- 共有ライブラリの未解決依存、SVE 命令の混入
- ラッパー経由の `eglinfo` / `vulkaninfo` の失敗、期待した Mesa / LLVM バージョン不一致、`kisak` の検出、パッケージ内ライブラリが実際にロードされていない場合

`.mesa-deployed-versions` は両 VPS のデプロイが成功した場合だけ更新されます。

### 手動で直前版へ戻す

`previous` は直前の正常リリースを指しています。

```bash
readlink -f /opt/mesa-llvmpipe/current
readlink -f /opt/mesa-llvmpipe/previous

sudo ln -s "$(readlink -f /opt/mesa-llvmpipe/previous)" /opt/mesa-llvmpipe/.current.manual
sudo mv -Tf /opt/mesa-llvmpipe/.current.manual /opt/mesa-llvmpipe/current
with-latest-mesa eglinfo -B -p surfaceless
```

手動切り替えは `.mesa-deployed-versions` を変更しません。最新の記録済みバージョンへ戻す場合は、`force_build=true` でワークフローを再実行してください（Release が残っていればビルドから再実行されます）。

### 完全アンインストール

自動処理は `/etc` の設定ファイルを追加していません。次のコマンドでラッパーとリリースを削除できます。

```bash
sudo rm -f /usr/local/bin/with-latest-mesa
sudo rm -rf /opt/mesa-llvmpipe
```

システム全体で有効化する手順（後述）を手動で行った場合は、その設定ファイルも削除してください。

`libllvm22`、`mesa-utils`、`vulkan-tools` は汎用パッケージであり、システムの Mesa や他の用途でも使われます。アンインストール時に自動削除する必要はありません。削除する場合は他への影響を確認してください（`ppa-purge` 後の公式 Mesa も LLVM 22 を使用します）。

## システム全体の既定として有効化する場合（任意・手動のみ）

自動では有効化しません。通常は `with-latest-mesa` の利用を推奨します。システム全体の既定にする場合は、影響と戻し方を理解したうえで手動で設定してください。xrdp / Xfce を含む全ユーザーのログインシェルに影響するため、SSH 接続を別に確保し、テスト後にログアウト / 再ログイン（または再起動）して確認してください。

有効化（`/etc/profile.d/mesa-llvmpipe.sh` を作成）:

```bash
sudo tee /etc/profile.d/mesa-llvmpipe.sh >/dev/null <<'EOF'
_mesa_llvmpipe_root="${MESA_LLVMPIPE_ROOT:-/opt/mesa-llvmpipe/current}"
if [ -d "$_mesa_llvmpipe_root/lib" ] && [ -f "$_mesa_llvmpipe_root/share/glvnd/egl_vendor.d/50_mesa.json" ]; then
  case ":${LD_LIBRARY_PATH:-}:" in
    *":$_mesa_llvmpipe_root/lib:"*) ;;
    *)
      LD_LIBRARY_PATH="$_mesa_llvmpipe_root/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
      export LD_LIBRARY_PATH
      ;;
  esac

  __EGL_VENDOR_LIBRARY_FILENAMES="$_mesa_llvmpipe_root/share/glvnd/egl_vendor.d/50_mesa.json"
  export __EGL_VENDOR_LIBRARY_FILENAMES

  for _mesa_llvmpipe_icd in "$_mesa_llvmpipe_root"/share/vulkan/icd.d/lvp_icd*.json; do
    if [ -f "$_mesa_llvmpipe_icd" ]; then
      VK_DRIVER_FILES="$_mesa_llvmpipe_icd"
      export VK_DRIVER_FILES
      break
    fi
  done

  __GLX_VENDOR_LIBRARY_NAME=mesa
  export __GLX_VENDOR_LIBRARY_NAME
  unset VK_ICD_FILENAMES
fi
unset _mesa_llvmpipe_root _mesa_llvmpipe_icd
EOF
# 現在のシェルにも反映して確認する場合
. /etc/profile.d/mesa-llvmpipe.sh
eglinfo -B -p surfaceless | grep -E 'llvmpipe|Mesa|LLVM'
```

無効化（元に戻す）:

```bash
sudo rm -f /etc/profile.d/mesa-llvmpipe.sh
# ログアウト / 再ログイン、または再起動後に確認
env | grep -E 'LD_LIBRARY_PATH|__EGL_VENDOR|VK_DRIVER_FILES' || true
eglinfo -B -p surfaceless | grep -E 'llvmpipe|Mesa|LLVM'
```

### xrdp / Xfce セッションで既定として使う場合（ssh-agent 対策）

Debian / Ubuntu の `/etc/X11/Xsession` は既定で `use-ssh-agent` を有効にしています。`/usr/bin/ssh-agent` は setgid `_ssh` で実行されるため、glibc がセッション起動時に `LD_LIBRARY_PATH` を除去します。`/etc/profile`（`/etc/profile.d`）は ssh-agent より前に読まれるので、他の変数は Xfce に届いても `LD_LIBRARY_PATH` だけが欠落します。`~/.xsessionrc` も ssh-agent より前に読まれるため、この用途では不十分です。

対象ユーザーの `~/.xsession` の先頭（`exec startxfce4` より前）で、プロファイルを再適用します:

```bash
if [ -r /etc/profile.d/mesa-llvmpipe.sh ]; then
  . /etc/profile.d/mesa-llvmpipe.sh
fi
```

- 反映には Xfce からログアウトして RDP 再接続（または再起動）が必要です。RDP クライアントのウィンドウを閉じるだけでは既存セッションへ再接続する場合があります。
- 確認例:
  ```bash
  glxinfo -B | grep -E 'OpenGL renderer|OpenGL version'
  tr '\0' '\n' < "/proc/$(pgrep -u "$USER" -x xfce4-session | head -n 1)/environ" | grep '^LD_LIBRARY_PATH='
  ```
- 元に戻す場合は `~/.xsession` から上記の追記を削除し、`/etc/profile.d/mesa-llvmpipe.sh` を削除してログアウト / 再ログインします。
- この対策は手動設定であり、GitHub Actions のデプロイ処理は `/etc/profile.d` や `~/.xsession` を変更しません。

補足:

- `/etc/profile.d` はログインシェル向けです。xrdp / Xfce などが `/etc/profile` を経由しない場合は反映されないことがあります。その場合は各アプリを `with-latest-mesa` 経由で起動するか、利用者側のセッション起動設定を確認してください。
- `/etc/ld.so.conf.d` に `/opt/mesa-llvmpipe/current/lib` を追加する方法は、システム Mesa と `libgallium` / `libEGL_mesa` などの SONAME が重複し、xrdp / Xfce や他アプリへ影響する恐れがあるため推奨しません。

## ファイル

- `.github/workflows/build-mesa.yml`: バージョン解決・ビルド・Release 公開・2 VPS への順次デプロイ・状態記録
- `scripts/build-mesa.sh`: 依存パッケージ導入、Mesa ビルド、検証、アーカイブと `SHA256SUMS` 作成
- `scripts/install-mesa.sh`: VPS 側の検証、アトミック切替、スモークテスト、ロールバック、世代管理
- `scripts/with-latest-mesa`: ラッパースクリプト（子プロセス限定で llvmpipe / Lavapipe を有効化）
- `.mesa-deployed-versions`: 両 VPS へのデプロイが成功した最後のバージョン（初回成功後に自動作成）
- `README.md`: このドキュメント

## セキュリティ・注意

- VPS の IP アドレス、ユーザー名、SSH 鍵、GitHub Token、PAT などの機密情報はリポジトリに含めません。Secrets / Variables と cron-job.org 側で管理してください。
- ワークフローは `workflow_dispatch` のみで起動し、`pull_request` では Secrets を参照しません。
- サードパーティ Action は次の 2 つだけをコミット SHA で固定しています。
  - `actions/checkout` `3d3c42e5aac5ba805825da76410c181273ba90b1`（v7.0.1）
  - `tailscale/github-action` `064b10558093f38325e838ddea35486bdc6b1d5c`（v4.4.0）
- ビルドランナーは `ubuntu-26.04-arm` を使用しています。もし利用できない場合は `ubuntu-24.04-arm` 上で `ubuntu:26.04` コンテナを使う代替構成を検討してください（その場合はコンテナ内でのビルド依存導入と sudo 相当の権限設定が必要です）。
- ビルド用の `wayland-protocols` 1.50 は、システムの wayland-protocols が 1.49 未満の場合に CI の一時プレフィックスへだけ導入され、VPS には追加されません。
- 既存の Wine / FEX 環境、Blender のインストール、固定 IP・SSH 設定、xrdp 設定・証明書、ユーザーデータは変更・削除しません。
