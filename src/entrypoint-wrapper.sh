#!/usr/bin/env bash
#
# entrypoint-wrapper.sh
#
# Dockerfile の ENTRYPOINT はこのスクリプトを指す(entrypoint.sh を直接は指さない)。
# systemd (PID1) が /etc/network/interfaces を読んで networking.service を
# 起動する前に、bridge向けの静的IP設定を書き出しておく必要があるため、
# generate-interfaces.sh を先に実行してから、
# 本来の entrypoint.sh (dockur/proxmox オリジナル、無改造) へ exec する。
#
# entrypoint.sh の中で network.sh が source されるが、NETWORK=N を
# 渡している前提なので configureNAT() 側は何もしない
# (このラッパーが書いた /etc/network/interfaces を上書きしない)。
#
# あわせて、アカウントデータベースの永続化 (doc/SPEC.md 14節) の
# 復元もここで行う。entrypoint.sh は起動のたびに環境変数 PASSWORD /
# PASSWORD_HASH で root パスワードを再設定してしまうため、保存済みの
# アカウント情報があれば先に /etc へ復元し、復元後の root ハッシュを
# PASSWORD_HASH として渡すことで、その再設定を実質的に無害化する
# (PASSWORD / PASSWORD_HASH が効くのは初回起動時だけになる)。

set -Eeuo pipefail

/usr/local/bin/generate-interfaces.sh

accounts_state="$(/usr/local/bin/persist-accounts.sh restore)"
if [ "${accounts_state}" = "restored" ]; then
  saved_root_hash="$(/usr/local/bin/persist-accounts.sh root-hash)"
  if [ -n "${saved_root_hash}" ]; then
    export PASSWORD_HASH="${saved_root_hash}"
  else
    # root のパスワードが空 (未設定) の状態もそのまま引き継ぐ。
    # PASSWORD_HASH が空だと entrypoint.sh は PASSWORD 側を使うため、
    # そちらも空にして初期値に戻らないようにする。
    export PASSWORD_HASH=""
    export PASSWORD=""
  fi
fi

exec /usr/local/bin/entrypoint.sh "$@"
