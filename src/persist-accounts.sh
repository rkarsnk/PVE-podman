#!/usr/bin/env bash
#
# persist-accounts.sh
#
# /etc のアカウントデータベース (passwd, group, shadow, gshadow,
# subuid, subgid) を名前付きボリューム pve-accounts
# (/var/lib/pve-accounts) に永続化する (doc/SPEC.md 14節)。
#
# 対処している問題は2つ。
#   (1) entrypoint.sh (dockur/proxmox オリジナル、無改造) は起動のたびに
#       環境変数 PASSWORD / PASSWORD_HASH で root パスワードを
#       再設定 (chpasswd) するため、変更した root パスワードが
#       再起動で初期値に戻ってしまう。
#   (2) /etc のアカウントファイルはコンテナの書き込みレイヤー上に
#       あるため、一般ユーザーの追加やパスワード変更がコンテナの
#       再作成 (podman rm + run 等) で消えてしまう。
#
# 使い方:
#   persist-accounts.sh restore
#       起動時 (entrypoint-wrapper.sh から entrypoint.sh の前に実行)。
#       保存済みのアカウントファイルがあれば /etc へ復元し、
#       標準出力に "restored" と出す。無ければ何もせず "fresh" と出す。
#   persist-accounts.sh save
#       稼働中 (systemd timer から定期的、およびシャットダウン時)。
#       /etc の現状をボリューム側へ保存する。変更があったファイル
#       だけを差し替える。
#   persist-accounts.sh root-hash
#       現在の /etc/shadow から root のパスワードハッシュを取り出して
#       標準出力に出す。entrypoint-wrapper.sh が、復元したハッシュを
#       PASSWORD_HASH として entrypoint.sh に渡すために使う。
#
# 環境変数 (主にテスト用。通常は変更不要):
#   PVE_ACCOUNTS_DIR  保存先ディレクトリ (既定: /var/lib/pve-accounts)
#   ACCOUNTS_ETC_DIR  アカウントファイルの置き場所 (既定: /etc)

set -Eeuo pipefail

STATE_DIR="${PVE_ACCOUNTS_DIR:-/var/lib/pve-accounts}"
ETC_DIR="${ACCOUNTS_ETC_DIR:-/etc}"

ACCOUNT_FILES="passwd group shadow gshadow subuid subgid"

# 標準出力は restore の戻り値 ("restored" / "fresh") と root-hash の
# 出力に使うため、ログは標準エラーへ出す。
info () { printf "%b%s%b" "\E[1;34m❯ \E[1;36m" "${1:-}" "\E[0m\n" >&2; }

cmd_restore() {
  if [ ! -f "${STATE_DIR}/shadow" ]; then
    echo "fresh"
    return 0
  fi

  local f
  for f in ${ACCOUNT_FILES}; do
    if [ -f "${STATE_DIR}/${f}" ]; then
      cp -a "${STATE_DIR}/${f}" "${ETC_DIR}/${f}"
    fi
  done

  info "persist-accounts: restored account database from ${STATE_DIR}"
  echo "restored"
}

cmd_save() {
  mkdir -p "${STATE_DIR}"

  local f changed=0
  for f in ${ACCOUNT_FILES}; do
    if [ ! -f "${ETC_DIR}/${f}" ]; then
      continue
    fi
    if [ -f "${STATE_DIR}/${f}" ] && cmp -s "${ETC_DIR}/${f}" "${STATE_DIR}/${f}"; then
      continue
    fi
    # 書き込み途中の不整合なコピーを残さないよう、一時ファイルに
    # 書いてから rename で差し替える。
    cp -a "${ETC_DIR}/${f}" "${STATE_DIR}/.${f}.tmp"
    mv "${STATE_DIR}/.${f}.tmp" "${STATE_DIR}/${f}"
    changed=1
  done

  if [ "${changed}" -eq 1 ]; then
    info "persist-accounts: saved account database to ${STATE_DIR}"
  fi
}

cmd_root_hash() {
  awk -F: '$1 == "root" { print $2; exit }' "${ETC_DIR}/shadow" 2>/dev/null || true
}

case "${1:-}" in
  restore)   cmd_restore ;;
  save)      cmd_save ;;
  root-hash) cmd_root_hash ;;
  *)
    echo "usage: $0 {restore|save|root-hash}" >&2
    exit 2
    ;;
esac
