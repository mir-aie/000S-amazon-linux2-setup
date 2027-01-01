#!/usr/bin/bash
# =============================================================================
# Amazon Linux 2023 (EC2) セットアップスクリプト
#   setup-ec2-al2023-setup.txt（手でコピペする版）をスクリプトにしたもの。
#
# 使い方（ec2-user で実行。root では実行しない）:
#   curl -fO https://raw.githubusercontent.com/mir-aie/000S-amazon-linux2-setup/master/setup-ec2-al2023-setup.sh
#   bash setup-ec2-al2023-setup.sh <production|dev> <サーバ名>
#
#   例) bash setup-ec2-al2023-setup.sh production prd-alert-01
#       bash setup-ec2-al2023-setup.sh dev        dev-alert-01
#
#   production : 本番環境（remote-update タイマーも入れる）
#   dev        : 検証環境
#   サーバ名   : プロンプトに表示する名前 (NICKNAME) と git の user.name に使う
#
# 何度実行しても大丈夫なように作ってある（済んでいる処理は飛ばす）。
# 途中で止まったら、原因を直してからもう一度同じコマンドで実行する。
# 最後に「人間がやること」を一覧で表示する。
# =============================================================================
set -Eeuo pipefail

RAW=https://raw.githubusercontent.com/mir-aie/000S-amazon-linux2-setup/master/files
GIT_EMAIL=dev@mir-ai.co.jp
S3_BUCKET=s3://ss-certificates-360491754249-ap-northeast-1-an

# ---------------------------------------------------------------- 引数
usage() {
  echo "使い方: bash $0 <production|dev> <サーバ名>" >&2
  echo "  例: bash $0 production prd-alert-01" >&2
  exit 1
}
[ $# -eq 2 ] || usage
case "$1" in
  production|prd|prod) ENV=production ;;
  dev|stg|staging|test) ENV=dev ;;
  *) echo "環境は production か dev を指定してください: $1" >&2; usage ;;
esac
SERVER_NAME=$2
[[ "$SERVER_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "サーバ名に使えるのは英数字と . _ - だけです: $SERVER_NAME" >&2; exit 1; }

if [ "$(id -u)" -eq 0 ]; then
  echo "root ではなく ec2-user で実行してください（必要なところは sudo で実行します）" >&2
  exit 1
fi
if ! sudo -n true 2>/dev/null; then
  echo "このサーバの sudo はパスワードが必要です。ec2-user のパスワードを入力してください。" >&2
  sudo -v || {
    echo "sudo が使えません。ec2-user のパスワードが分からない場合は、sudo できる別の方法" >&2
    echo "（SSM Session Manager 等）で /etc/sudoers.d/90-cloud-init-users に次の1行を入れてから再実行してください:" >&2
    echo "  ec2-user ALL=(ALL) NOPASSWD:ALL" >&2
    exit 1
  }
fi

# ---------------------------------------------------------------- ログ・共通関数
LOG=~/setup-ec2-al2023-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1

STEP=0
CURRENT=""
TODOS=()      # 最後に表示する「人間がやること」
WARNS=()      # 最後に表示する「うまくいかなかったこと」

step() { STEP=$((STEP + 1)); CURRENT="$*"; echo; echo "===== [$STEP] $* ====="; }
info() { echo "  - $*"; }
warn() { echo -e "  \e[33m[WARN]\e[0m $*"; WARNS+=("$*"); }
todo() { TODOS+=("$*"); }
fetch() { curl -fsSL --retry 3 -o "$2" "$RAW/$1"; }   # fetch <files/ のファイル名> <保存先>
on_error() {
  echo
  echo -e "\e[31m[ERROR]\e[0m [$STEP] $CURRENT の途中、$1 行目で失敗しました（終了コード $2）"
  echo "        原因を直してから、もう一度同じコマンドで実行してください: bash $0 $ENV $SERVER_NAME"
  echo "        ログ: $LOG"
}
trap 'on_error $LINENO $?' ERR

echo "セットアップ開始: 環境=$ENV / サーバ名=$SERVER_NAME / $(uname -m) / ログ=$LOG"

# sudo のパスワード入力が途中で切れないように、裏で更新し続ける
( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p ~/bin

# =============================================================================
step "シェルプロンプトにサーバ名を表示"
echo "export NICKNAME=$SERVER_NAME" | sudo tee /etc/profile.d/prompt.sh >/dev/null
sudo sed -i "s/\\\u@\\\h /\\\u@\$NICKNAME /" /etc/bashrc
info "/etc/profile.d/prompt.sh: export NICKNAME=$SERVER_NAME"

# =============================================================================
step "システム更新（releasever=latest に固定）"
sudo dnf upgrade -y --releasever=latest
# AL2023 はリリースバージョンが固定されるため、--releasever=latest はそのコマンド1回にしか効かない。
# latest に固定して、以降の dnf と dnf-automatic が常に最新リリースを見るようにする。
echo latest | sudo tee /etc/dnf/vars/releasever >/dev/null

info "パッケージがあるか確認"
for p in php8.4-pecl-apcu php8.4-pecl-igbinary php8.4-pecl-redis6 php8.4-pecl-msgpack \
         php-pear ImageMagick ImageMagick-devel redis6 python3-boto3 \
         amazon-cloudwatch-agent postfix mariadb1011-server cronie acl libatomic; do
  if dnf list -q "$p" >/dev/null 2>&1; then echo "    OK  $p"; else echo "    NG  $p"; warn "dnf にパッケージがありません: $p"; fi
done

# =============================================================================
step "タイムゾーン・言語"
sudo timedatectl set-timezone Asia/Tokyo
sudo dnf install -y glibc-langpack-ja
sudo localectl set-locale LANG=ja_JP.UTF-8

# =============================================================================
step "swap (2GB)"
# AL2023 の EC2 には swap が無いため、一時的にメモリが足りなくなっただけで
# OOM killer が mariadb 等を強制終了してしまう。
if [ ! -f /swapfile ]; then
  sudo dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
fi
swapon --show=NAME --noheadings | grep -qx /swapfile || sudo swapon /swapfile
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile swap swap defaults 0 0' | sudo tee -a /etc/fstab >/dev/null
echo 'vm.swappiness = 10' | sudo tee /etc/sysctl.d/99-swappiness.conf >/dev/null
sudo sysctl -p /etc/sysctl.d/99-swappiness.conf
free -h

# =============================================================================
step "httpd"
sudo dnf install -y httpd
fetch var_www_html_index.html               "$WORK/index.html"
fetch etc_httpd_confd_security_conf.txt     "$WORK/security.conf"
fetch etc_httpd_confd_security_strict_conf.txt "$WORK/security_strict.conf"
sudo install -m 0644 "$WORK/index.html" /var/www/html/index.html
sudo install -m 0644 "$WORK/security.conf" "$WORK/security_strict.conf" /etc/httpd/conf.d/
if [ -f /etc/httpd/conf.d/vhost-000.conf ]; then
  info "vhost-000.conf はすでにあるので上書きしない"
else
  fetch etc_httpd_confd_vhost_000.txt "$WORK/vhost-000.conf"
  sudo install -m 0644 "$WORK/vhost-000.conf" /etc/httpd/conf.d/
fi

# Apache のログに X-Forwarded-For もつける
[ -f /etc/httpd/conf/httpd.conf.org ] || sudo cp -p /etc/httpd/conf/httpd.conf /etc/httpd/conf/httpd.conf.org
sudo sed -i -e "s/{User-Agent}i\\\\\"\" combined$/{User-Agent}i\\\\\" %{X-Forwarded-For}i\" combined/" /etc/httpd/conf/httpd.conf
diff /etc/httpd/conf/httpd.conf.org /etc/httpd/conf/httpd.conf || true

# Safari の http2 エラーを回避
sudo sed -i -e "s/^LoadModule/#LoadModule/g" /etc/httpd/conf.modules.d/10-h2.conf

printf 'KeepAlive On\nKeepAliveTimeout 120\n' | sudo tee /etc/httpd/conf.d/keepalive.conf >/dev/null

sudo systemctl enable --now httpd

# =============================================================================
step "セキュリティパッチ自動適用 (dnf-automatic)"
sudo dnf install -y dnf-automatic
sudo sed -i -E \
  -e 's/^upgrade_type *=.*/upgrade_type = security/' \
  -e 's/^apply_updates *=.*/apply_updates = yes/' \
  /etc/dnf/automatic.conf
grep -Eq '^upgrade_type *= *security' /etc/dnf/automatic.conf || warn "/etc/dnf/automatic.conf の upgrade_type = security を手で設定してください"
grep -Eq '^apply_updates *= *yes'     /etc/dnf/automatic.conf || warn "/etc/dnf/automatic.conf の apply_updates = yes を手で設定してください"
# apply_updates = yes で適用まで行うので dnf-automatic.timer だけ動かす（install.timer と両方だと二重実行）
sudo systemctl disable --now dnf-automatic-install.timer 2>/dev/null || true
sudo systemctl enable --now dnf-automatic.timer

# =============================================================================
step "redis6"
sudo dnf install -y redis6
sudo systemctl enable --now redis6

# =============================================================================
step "PHP 8.4"
# アーキテクチャ (.x86_64) は指定しない（Graviton / aarch64 でも同じ行で入るように）
sudo dnf install -y php8.4 php8.4-cli php8.4-fpm php8.4-common php8.4-devel php8.4-opcache \
  php8.4-mbstring php8.4-intl php8.4-gd php8.4-zip php8.4-xml php8.4-pdo php8.4-mysqlnd \
  php8.4-process php8.4-sodium php8.4-bcmath php-pear \
  php8.4-gmp php8.4-pecl-apcu php8.4-pecl-igbinary php8.4-pecl-msgpack php8.4-pecl-redis6 php8.4-soap

[ -f /etc/php.ini.default ] || sudo cp -p /etc/php.ini /etc/php.ini.default
sudo sed -i -E \
  -e 's/^expose_php *=.*/expose_php = Off/' \
  -e 's/^memory_limit *=.*/memory_limit = 512M/' \
  -e 's/^post_max_size *=.*/post_max_size = 64M/' \
  -e 's/^upload_max_filesize *=.*/upload_max_filesize = 16M/' \
  -e 's/^;? *max_input_vars *=.*/max_input_vars = 5000/' \
  -e 's/^max_file_uploads *=.*/max_file_uploads = 50/' \
  -e 's|^;? *date\.timezone *=.*|date.timezone = Asia/Tokyo|' \
  /etc/php.ini
diff /etc/php.ini.default /etc/php.ini || true

# =============================================================================
step "ImageMagick / imagick"
sudo dnf install -y ImageMagick ImageMagick-devel
# pecl でインストール済みなら pecl install はしない（"already installed" で失敗するため）
if sudo pecl list 2>/dev/null | grep -qi '^imagick '; then
  info "pecl の imagick はインストール済み"
else
  # pecl が ImageMagick のインストール先を聞いてくるので、Enter（自動検出）を送る
  printf '\n' | sudo pecl install imagick
fi
# PHP が imagick を読み込んでいなければ ini を作る（すでに読み込んでいれば二重読込みになるので作らない）
if php -m 2>/dev/null | grep -qix imagick; then
  info "imagick は PHP に読み込まれている"
else
  echo "extension=imagick.so" | sudo tee /etc/php.d/50-imagick.ini >/dev/null
  info "/etc/php.d/50-imagick.ini を作成"
fi
# redis 拡張は dnf の php8.4-pecl-redis6 で入るので、pecl install redis はしない（二重読込みになる）
php -r 'echo "  - ", Imagick::getVersion()["versionString"], PHP_EOL;' || warn "imagick が読み込めません（php -m | grep imagick で確認）"

# =============================================================================
step "php-fpm（ワーカー数・apache と ec2-user の共有設定）"
[ -f /etc/php-fpm.d/www.conf.original ] || sudo cp -p /etc/php-fpm.d/www.conf /etc/php-fpm.d/www.conf.original

# max_children の目安: (メモリ − MariaDB 1GB − queue:work 0.7GB − OS 0.3GB) ÷ 150MB（4GB → 13 / 8GB → 41）
MEM_MB=$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo)
MAX_CHILDREN=$(( (MEM_MB - 2000) / 150 )); [ "$MAX_CHILDREN" -lt 2 ] && MAX_CHILDREN=2
# php-fpm は min_spare ≦ start ≦ max_spare ≦ max_children でないと起動しないので、
# 通常は 2 / 3 / 5 にし、メモリが少なく max_children が小さいときは max_children に合わせて小さくする
MAX_SPARE=$(( MAX_CHILDREN < 5 ? MAX_CHILDREN : 5 ))
MIN_SPARE=$(( MAX_SPARE < 2 ? MAX_SPARE : 2 ))
START_SERVERS=$(( MAX_SPARE < 3 ? MAX_SPARE : 3 ))
info "メモリ ${MEM_MB}MB → pm.max_children = $MAX_CHILDREN / start_servers = $START_SERVERS / min_spare = $MIN_SPARE / max_spare = $MAX_SPARE"
[ "$MEM_MB" -lt 3500 ] && warn "メモリが ${MEM_MB}MB しかありません。php-fpm のワーカーを $MAX_CHILDREN に絞りました（4GB 以上を推奨）"
sudo sed -i -E \
  -e "s/^;?pm\.max_children *=.*/pm.max_children = $MAX_CHILDREN/" \
  -e "s/^;?pm\.start_servers *=.*/pm.start_servers = $START_SERVERS/" \
  -e "s/^;?pm\.min_spare_servers *=.*/pm.min_spare_servers = $MIN_SPARE/" \
  -e "s/^;?pm\.max_spare_servers *=.*/pm.max_spare_servers = $MAX_SPARE/" \
  -e 's/^;?pm\.max_requests *=.*/pm.max_requests = 500/' \
  /etc/php-fpm.d/www.conf
diff /etc/php-fpm.d/www.conf.original /etc/php-fpm.d/www.conf || true
sudo php-fpm -t

# 1. ec2-user を apache グループに入れる（再ログイン後に有効）
sudo usermod -aG apache ec2-user
# 2. php-fpm が作るファイルをグループ書込み可にする
sudo mkdir -p /etc/systemd/system/php-fpm.service.d
printf '[Service]\nUMask=0002\n' | sudo tee /etc/systemd/system/php-fpm.service.d/umask.conf >/dev/null
sudo systemctl daemon-reload
# 3. ec2-user (artisan / cron / 手作業) が作るファイルもグループ書込み可にする
grep -q '^umask 0002' ~/.bashrc || echo 'umask 0002' >> ~/.bashrc
# 4. ACL (laravel_shared_perms.sh で使う)
sudo dnf install -y acl
# 注意: php-fpm / httpd は PrivateTmp=true なので、apache と ec2-user の /tmp は別物。
#       共有したい一時ファイルは storage/app/mir_tmp 等に作ること。

sudo systemctl enable php-fpm
sudo systemctl restart php-fpm
if php -v 2>&1 | grep -qi warning; then
  php -v 2>&1 | grep -i warning
  warn "PHP の起動時に警告が出ています（拡張の二重読込み等）"
fi

# =============================================================================
step "journald の上限 (SystemMaxUse=500M)"
if grep -Eq '^#?SystemMaxUse=' /etc/systemd/journald.conf; then
  sudo sed -i -E 's/^#?SystemMaxUse=.*/SystemMaxUse=500M/' /etc/systemd/journald.conf
else
  sudo sed -i '/^\[Journal\]/a SystemMaxUse=500M' /etc/systemd/journald.conf
fi
sudo systemctl restart systemd-journald

# =============================================================================
step "git / composer"
sudo dnf install -y git
if command -v composer >/dev/null 2>&1; then
  info "composer はインストール済み"
else
  (cd "$WORK" && curl -fsSL https://getcomposer.org/installer | php)
  sudo install -m 0755 "$WORK/composer.phar" /usr/local/bin/composer
fi
composer --version

# =============================================================================
step "node (nvm / ec2-user 配下)"
# 公式ビルドの node は libatomic.so.1 を使うが、AL2023 には入っていないので先に入れる
sudo dnf install -y libatomic
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] || curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
set +u   # nvm.sh は未定義変数を使うので一時的に -u を外す
# shellcheck disable=SC1091
. "$NVM_DIR/nvm.sh"
nvm install --lts
set -u
node -e "console.log('  - Running Node.js ' + process.version)"

# =============================================================================
step "MariaDB 10.11"
sudo dnf install -y mariadb1011 mariadb1011-server
sudo systemctl enable --now mariadb
# mysql_secure_installation と同じ内容（匿名ユーザー・リモート root・test DB の削除）を自動で行う。
# root は unix_socket 認証（sudo mysql で入る）のままにする。
sudo mysql <<'SQL'
DELETE FROM mysql.global_priv WHERE User='';
DELETE FROM mysql.global_priv WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
FLUSH PRIVILEGES;
SQL
info "匿名ユーザー・リモート root・test DB を削除しました"

# =============================================================================
step "sox（mp3 対応版をソースからビルド）"
sox_has_mp3() { command -v sox >/dev/null 2>&1 && sox -h 2>&1 | grep '^AUDIO FILE FORMATS' | grep -qw mp3; }
if sox_has_mp3; then
  info "sox は mp3 対応済み: $(command -v sox)"
else
  # dnf 版の sox は mp3 に対応していないので消す
  sudo dnf remove -y sox || true
  sudo dnf install -y gcc gcc-c++ make autoconf automake libtool \
    libsndfile-devel flac-devel libvorbis-devel libogg-devel
  # /usr/local/lib のライブラリ (libmad / lame) を /usr/bin/sox から使えるようにする
  echo /usr/local/lib | sudo tee /etc/ld.so.conf.d/usr-local-lib.conf >/dev/null

  SRC="$WORK/sox-build"; mkdir -p "$SRC"; cd "$SRC"
  # libmad（mp3 デコード）
  curl -fsSL --retry 3 -o libmad-0.15.1b.tar.gz https://downloads.sourceforge.net/project/mad/libmad/0.15.1b/libmad-0.15.1b.tar.gz
  tar xzf libmad-0.15.1b.tar.gz
  (cd libmad-0.15.1b && sed -i 's/-fforce-mem//' configure \
     && ./configure --prefix=/usr/local && make -j"$(nproc)" && sudo make install)
  # LAME（mp3 エンコード）
  curl -fsSL --retry 3 -o lame-3.100.tar.gz https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz
  tar xzf lame-3.100.tar.gz
  (cd lame-3.100 && ./configure --prefix=/usr/local && make -j"$(nproc)" && sudo make install)
  sudo ldconfig
  # sox
  curl -fsSL --retry 3 -o sox-14.4.2.tar.gz https://downloads.sourceforge.net/project/sox/sox/14.4.2/sox-14.4.2.tar.gz
  tar xzf sox-14.4.2.tar.gz
  (cd sox-14.4.2 && CPPFLAGS=-I/usr/local/include LDFLAGS=-L/usr/local/lib ./configure --prefix=/usr \
     && make -j"$(nproc)" && sudo make install)
  sudo ldconfig
  cd ~
  hash -r
  sox_has_mp3 && info "sox を mp3 対応でビルドしました: $(command -v sox)" || warn "sox が mp3 に対応していません（sox -h で確認）"
fi

# =============================================================================
step "ffmpeg / ffprobe"
if [ -x /usr/local/bin/ffmpeg ] && [ -x /usr/local/bin/ffprobe ]; then
  info "ffmpeg はインストール済み"
else
  # AL2023 の標準リポジトリには ffmpeg が無いため、静的ビルド (https://johnvansickle.com/ffmpeg/) を入れる
  case "$(uname -m)" in
    x86_64)  FFMPEG_ARCH=amd64 ;;
    aarch64) FFMPEG_ARCH=arm64 ;;
    *)       FFMPEG_ARCH= ; warn "ffmpeg: 未対応のアーキテクチャ $(uname -m)" ;;
  esac
  mkdir -p "$WORK/ffmpeg"; cd "$WORK/ffmpeg"
  if [ -n "$FFMPEG_ARCH" ] \
     && curl -fsSLO https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-$FFMPEG_ARCH-static.tar.xz \
     && curl -fsSLO https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-$FFMPEG_ARCH-static.tar.xz.md5 \
     && md5sum -c ffmpeg-release-$FFMPEG_ARCH-static.tar.xz.md5; then
    tar xf ffmpeg-release-$FFMPEG_ARCH-static.tar.xz
    sudo install -m 0755 ffmpeg-*-static/ffmpeg ffmpeg-*-static/ffprobe /usr/local/bin/
  else
    # 取得に失敗した場合は、このリポジトリに置いてある x86_64 版を使う
    warn "ffmpeg の静的ビルドが取れなかったので、リポジトリ同梱版 (x86_64) を入れました"
    fetch bin/al2023/ffmpeg/ffmpeg  ffmpeg
    fetch bin/al2023/ffmpeg/ffprobe ffprobe
    sudo install -m 0755 ffmpeg ffprobe /usr/local/bin/
  fi
  cd ~
fi
sudo -u apache /usr/local/bin/ffmpeg -version | head -1

# =============================================================================
step "Ghostscript"
sudo dnf install -y ghostscript || warn "ghostscript をインストールできません"
command -v gs >/dev/null 2>&1 && info "gs $(gs --version)"

# =============================================================================
step "多言語フォント"
# AL2023 はパッケージ名が AL2 と違うものがある（CJK は言語別ではなく google-noto-sans-cjk-* にまとまっている等）。
# 言語ごとに候補を順に調べ、dnf にある最初のものを入れる。どれも無ければ WARN にする。
FONT_PKGS=()
add_font() {   # add_font <ラベル> <候補1> [候補2 ...]
  local label=$1; shift
  local p
  for p in "$@"; do
    if dnf list -q "$p" >/dev/null 2>&1; then
      info "$label: $p"
      FONT_PKGS+=("$p")
      return
    fi
  done
  warn "フォント ($label) のパッケージが dnf にありません: $*"
}
add_font "IPA ゴシック"    ipa-gothic-fonts
add_font "IPA 明朝"        ipa-mincho-fonts
add_font "IPA Pゴシック"   ipa-pgothic-fonts
add_font "IPA P明朝"       ipa-pmincho-fonts
add_font "汎用・id・vi"    google-noto-sans-fonts
add_font "ja 日本語"       google-noto-sans-japanese-fonts            google-noto-sans-cjk-ttc-fonts google-noto-sans-cjk-fonts
add_font "zh 簡体字"       google-noto-sans-simplified-chinese-fonts  google-noto-sans-cjk-ttc-fonts google-noto-sans-cjk-fonts
add_font "tw 繁体字"       google-noto-sans-traditional-chinese-fonts google-noto-sans-cjk-ttc-fonts google-noto-sans-cjk-fonts
add_font "ko 韓国語"       google-noto-sans-korean-fonts              google-noto-sans-cjk-ttc-fonts google-noto-sans-cjk-fonts
add_font "th タイ"         google-noto-sans-thai-fonts
add_font "ph タガログ"     google-noto-sans-tagalog-fonts
add_font "ne/hi デーヴァナーガリー" google-noto-sans-devanagari-fonts
add_font "タイ・ヴィエト"  google-noto-sans-tai-viet-fonts
add_font "si シンハラ"     google-noto-sans-sinhala-fonts
add_font "ta タミル"       google-noto-sans-tamil-fonts
add_font "km クメール"     google-noto-sans-khmer-fonts
add_font "my ミャンマー"   google-noto-sans-myanmar-fonts
add_font "mn モンゴル"     google-noto-sans-mongolian-fonts
if [ ${#FONT_PKGS[@]} -gt 0 ]; then
  # CJK の候補が重複するので、同じパッケージは1回だけ渡す
  mapfile -t FONT_PKGS < <(printf '%s\n' "${FONT_PKGS[@]}" | sort -u)
  sudo dnf install -y fontconfig "${FONT_PKGS[@]}"
  sudo fc-cache -f
  info "日本語フォント: $(fc-list :lang=ja family | head -3 | tr '\n' ' ')"
fi

# =============================================================================
step "Chrome（PDF 生成・スクリーンショット用）"
# AL2 では EPEL の chromium を入れていたが、AL2023 は EPEL が使えず chromium のパッケージも無い。
# 代わりに Google 公式の google-chrome-stable を入れる（Google が配布しているのは x86_64 版のみ）。
if command -v google-chrome-stable >/dev/null 2>&1; then
  info "Chrome はインストール済み: $(google-chrome-stable --version)"
elif [ "$(uname -m)" = x86_64 ]; then
  sudo tee /etc/yum.repos.d/google-chrome.repo >/dev/null <<'EOF'
[google-chrome]
name=google-chrome
baseurl=https://dl.google.com/linux/chrome/rpm/stable/x86_64
enabled=1
gpgcheck=1
gpgkey=https://dl.google.com/linux/linux_signing_key.pub
EOF
  if sudo dnf install -y google-chrome-stable; then
    info "$(google-chrome-stable --version)"
  else
    warn "google-chrome-stable をインストールできません（dnf の依存関係エラーを確認してください）"
  fi
else
  warn "Chrome: $(uname -m) 用の Google Chrome はありません（Graviton では puppeteer 同梱の Chrome 等を使う）"
fi
if command -v google-chrome-stable >/dev/null 2>&1; then
  # AL2 の chromium と同じコマンド名でも呼べるようにする（アプリ側のパス指定を変えずに済むように）
  for n in chromium chromium-browser; do
    if ! command -v "$n" >/dev/null 2>&1; then
      sudo ln -s "$(command -v google-chrome-stable)" "/usr/local/bin/$n"
      info "/usr/local/bin/$n → google-chrome-stable"
    fi
  done
  # apache のホーム (/usr/share/httpd) は root 所有で、apache からは書けない。
  # Chrome は --user-data-dir を指定しても ~/.local 等に書こうとし、書けないと crashpad が落ちて起動しない
  # （chrome_crashpad_handler: --database is required）。
  # アプリ (php-fpm = apache) から Chrome を使えるように、Chrome が使うディレクトリだけ apache 所有で作る。
  APACHE_HOME=$(getent passwd apache | cut -d: -f6)
  for d in .local .config .cache .pki; do
    sudo install -d -o apache -g apache -m 0700 "$APACHE_HOME/$d"
  done
  info "$APACHE_HOME/{.local,.config,.cache,.pki} を apache 所有で作成"
  # プロファイルは一時ディレクトリに作る（テスト用）
  CHROME_TMP=$(sudo -u apache mktemp -d)
  if sudo -u apache timeout 60 google-chrome-stable --headless=new --no-sandbox --disable-gpu \
       --user-data-dir="$CHROME_TMP" --dump-dom 'data:text/html,<p>ok</p>' 2>/dev/null | grep -q '<p>ok</p>'; then
    info "apache でヘッドレス起動 OK"
  else
    warn "apache で Chrome のヘッドレス起動に失敗しました"
  fi
  sudo rm -rf "$CHROME_TMP"
fi

# =============================================================================
step "Laravel 用ディレクトリ・logrotate"
# 誰でも書ける (a+w) にはせず、ec2-user と apache グループだけが書けるようにする
# 2775 の 2 (setgid) で、配下に作ったディレクトリも apache グループを引き継ぐ
for d in /var/www/production /var/www/dev; do
  sudo mkdir -p "$d"
  sudo chown ec2-user:apache "$d"
  sudo chmod 2775 "$d"
done
fetch etc_logrotated_laravel.txt     "$WORK/laravel.conf"
fetch etc_logrotated_laravel_dev.txt "$WORK/laravel_dev.conf"
sudo install -o root -g root -m 0644 "$WORK/laravel.conf" "$WORK/laravel_dev.conf" /etc/logrotate.d/

# =============================================================================
step "Supervisor"
SUP=/etc/supervisord/supervisord.conf
sudo dnf install -y python3-pip
sudo python3 -m pip install supervisor
sudo mkdir -p /etc/supervisord/conf.d
# 新規なら雛形から、既存ならその内容から作り、足りない設定（認証・umask 等）を補う。
# 何度実行しても同じ結果になるようにしてある。
SUP_NEW="$WORK/supervisord.conf.new"
if sudo test -f $SUP; then
  sudo cat $SUP > "$SUP_NEW"; SUP_EXISTS=1
else
  /usr/local/bin/echo_supervisord_conf > "$SUP_NEW"; SUP_EXISTS=0
fi
sed -i -E \
  -e 's/^;\[inet_http_server\]/[inet_http_server]/' \
  -e 's/^;port=127\.0\.0\.1:9001/port=127.0.0.1:9001/' \
  -e 's|logfile=/tmp/supervisord\.log|logfile=/var/log/supervisord.log|' \
  -e 's|/tmp/supervisord\.pid|/var/run/supervisord.pid|' \
  -e 's|^serverurl=unix://|; serverurl=unix://|' \
  -e 's|^;serverurl=http://127\.0\.0\.1:9001|serverurl=http://127.0.0.1:9001|' \
  -e 's/^;\[include\]/[include]/' \
  -e 's|^;files = relative/directory/\*\.ini|files = /etc/supervisord/conf.d/*.conf|' \
  -e 's/^;umask=022( +; process file creation umask)/umask=002\1/' \
  "$SUP_NEW"
# 管理画面 (127.0.0.1:9001) に認証をかける。認証なしだと apache 等サーバ上の誰でもキューを止め・起動できる。
# [inet_http_server] と [supervisorctl] に同じ ID / パスワードを入れる。
# すでにパスワードがあればそれを使い（supervisorctl 側と食い違わないように）、無ければ作る。
sup_pass() { awk -v want="$1" '/^\[/{s=$1} s==want && /^password=/{sub(/^password=/,""); sub(/[ \t].*/,""); print; exit}' "$SUP_NEW"; }
SUPERVISOR_PASS=$(sup_pass '[inet_http_server]')
[ -n "$SUPERVISOR_PASS" ] || SUPERVISOR_PASS=$(sup_pass '[supervisorctl]')
[ -n "$SUPERVISOR_PASS" ] || SUPERVISOR_PASS=$(openssl rand -hex 16)
# username= / password= の行（コメントの雛形行も含む）はその場で書き換え、無ければセクションの末尾に足す
awk -v pass="$SUPERVISOR_PASS" '
  function flush_missing() {
    if (tgt) { if (!u) print "username=supervisor"; if (!p) print "password=" pass }
    for (i = 0; i < blanks; i++) print ""; blanks = 0
  }
  /^\[/       { flush_missing(); sec=$1; tgt=(sec=="[inet_http_server]" || sec=="[supervisorctl]"); u=p=0; print; next }
  /^[ \t]*$/  { blanks++; next }
  { for (i = 0; i < blanks; i++) print ""; blanks = 0 }
  tgt && /^;?username=/ { if (!u) print "username=supervisor"; u=1; next }
  tgt && /^;?password=/ { if (!p) print "password=" pass;      p=1; next }
  { print }
  END { flush_missing() }' "$SUP_NEW" > "$SUP_NEW.2"
mv "$SUP_NEW.2" "$SUP_NEW"
unset SUPERVISOR_PASS
grep -q '^\[inet_http_server\]' "$SUP_NEW" || warn "$SUP に [inet_http_server] がありません（手で確認してください）"

if sudo cmp -s "$SUP_NEW" $SUP; then
  info "$SUP は設定済み"
  SUP_CHANGED=0
else
  if [ "$SUP_EXISTS" = 1 ]; then
    sudo cp -p $SUP "$SUP.bak.$(date +%Y%m%d-%H%M%S)"
    info "$SUP に足りない設定を追加しました（元のファイルは $SUP.bak.* に保存）"
  fi
  sudo install -m 0600 "$SUP_NEW" $SUP
  [ "$SUP_EXISTS" = 1 ] || sudo cp -p $SUP $SUP.original
  # 差分を表示（パスワードは伏せる）
  sudo diff "$(sudo ls -t $SUP.bak.* $SUP.original 2>/dev/null | head -1)" $SUP \
    | sed -E 's/^([<>] password=).*/\1********/' || true
  SUP_CHANGED=1
fi
rm -f "$SUP_NEW"
# パスワードが書かれているので root だけが読めるようにする（supervisorctl は sudo で実行する）
sudo chmod 600 $SUP
sudo ln -sf $SUP /etc/supervisord.conf
fetch etc_systemd_system_supervisord_service.txt "$WORK/supervisord.service"
# supervisord は -n で動かすので conf の umask は効かない。queue worker の umask 002 は service の UMask=0002 で設定する
if ! cmp -s "$WORK/supervisord.service" /etc/systemd/system/supervisord.service; then
  sudo install -m 0644 "$WORK/supervisord.service" /etc/systemd/system/supervisord.service
  SUP_CHANGED=1
fi
sudo systemctl daemon-reload
if [ "$SUP_CHANGED" = 1 ] && systemctl is-active -q supervisord; then
  # 再起動するとキューワーカーも全部再起動するので、スクリプトでは再起動しない
  todo "supervisord の設定 (supervisord.conf / supervisord.service) を変更したので、キューが空いている時間に再起動する
       sudo systemctl restart supervisord
       確認: curl -s -o /dev/null -w '%{http_code}\\n' http://127.0.0.1:9001/  → 401 / sudo /usr/local/bin/supervisorctl status"
fi
sudo systemctl enable --now supervisord

# =============================================================================
step "~/bin のスクリプト"
cd ~/bin
for f in skyfish_setup_production.sh skyfish_update_test.sh skyfish_deploy.sh skyfish_setup_env.py \
         skyfish_remote_update.py skyfish_host_status.py skyfish_log_uploader.sh skyfish_setup_dev.sh \
         laravel_shared_perms.sh \
         etc_sytemd_system_BASENAME_service.txt etc_sytemd_system_BASENAME_timer.txt; do
  fetch "$f" "$f" || warn "~/bin/$f を取得できませんでした"
done
chmod +x ./*.sh ./*.py
cd ~

# =============================================================================
step "host-status タイマー（全環境）"
fetch etc_sytemd_system_mir-skyfish-host-status-service.txt "$WORK/mir-skyfish-host-status.service"
fetch etc_sytemd_system_mir-skyfish-host-status-timer.txt   "$WORK/mir-skyfish-host-status.timer"
sudo install -m 0644 "$WORK"/mir-skyfish-host-status.{service,timer} /etc/systemd/system/
[ -f /usr/lib/systemd/system/acpid.socket ] && sudo sed -i "s|/var/run/acpid.socket|/run/acpid.socket|" /usr/lib/systemd/system/acpid.socket
sudo systemd-analyze verify /etc/systemd/system/mir-skyfish-host-status.* || warn "mir-skyfish-host-status の systemd-analyze verify で警告"
sudo systemctl daemon-reload
sudo systemctl enable mir-skyfish-host-status.timer
sudo systemctl restart mir-skyfish-host-status.timer
systemctl list-timers --no-pager mir-skyfish-host-status.timer

# =============================================================================
if [ "$ENV" = production ]; then
  step "remote-update タイマー（本番環境のみ）"
  fetch etc_sytemd_system_mir-skyfish-remote-update-service.txt "$WORK/mir-skyfish-remote-update.service"
  fetch etc_sytemd_system_mir-skyfish-remote-update-timer.txt   "$WORK/mir-skyfish-remote-update.timer"
  sudo install -m 0644 "$WORK"/mir-skyfish-remote-update.{service,timer} /etc/systemd/system/
  sudo systemd-analyze verify /etc/systemd/system/mir-skyfish-remote-update.* || warn "mir-skyfish-remote-update の systemd-analyze verify で警告"
  sudo systemctl daemon-reload
  sudo systemctl enable mir-skyfish-remote-update.timer
  sudo systemctl restart mir-skyfish-remote-update.timer
  systemctl list-timers --no-pager mir-skyfish-remote-update.timer
fi

# =============================================================================
step "boto3 / cronie"
sudo dnf install -y python3-boto3 cronie
sudo systemctl enable --now crond

# =============================================================================
step "エイリアス (~/.bash_profile)"
if grep -q '^# >>> MIRAiE aliases >>>' ~/.bash_profile 2>/dev/null; then
  info "エイリアスは登録済み"
else
  cat >> ~/.bash_profile <<'EOF'
# >>> MIRAiE aliases >>>
alias lg="tail -f storage/logs/laravel.log | grep -v -E '^#'"
alias lt="tail -1000 storage/logs/laravel.log | grep -v -E '^#'"
alias cdprd="cd /var/www/production/; pwd"
alias cddev="cd /var/www/dev/; pwd"
alias cdsup="cd /etc/supervisord/conf.d; pwd"
alias cdhttpd="cd /etc/httpd/conf.d; pwd"
alias cdsys="cd /etc/systemd/system; pwd"
alias upd="git pull && php artisan optimize && ~/bin/laravel_shared_perms.sh . && php artisan queue:restart"
alias spu="sudo /usr/local/bin/supervisorctl update"
alias sps="sudo /usr/local/bin/supervisorctl status"
alias art="sudo -u apache php artisan"
# <<< MIRAiE aliases <<<
EOF
fi
bash -n ~/.bash_profile

# =============================================================================
step "git 設定・GitHub 用 ssh 鍵"
git config --global user.name "$SERVER_NAME"
git config --global user.email "$GIT_EMAIL"
if [ -f ~/.ssh/id_ed25519 ]; then
  info "~/.ssh/id_ed25519 はすでにあるので作り直さない"
else
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  ssh-keygen -t ed25519 -C "$GIT_EMAIL" -N "" -f ~/.ssh/id_ed25519
fi
# github.com のホスト鍵を登録しておく（初回の ssh -T で yes/no を聞かれないように）
ssh-keyscan -t ed25519 github.com 2>/dev/null >> ~/.ssh/known_hosts || true
sort -u -o ~/.ssh/known_hosts ~/.ssh/known_hosts

# =============================================================================
step "AWS IoT 証明書・MQTT 署名鍵（S3 から取得）"
# Laravel は apache で動くので、root:apache / 640 にして apache 以外からは読めないようにする。
if aws sts get-caller-identity >/dev/null 2>&1; then
  CERT_DIR=/etc/MIRAiE/server_iot_certs
  SIGNING_KEY_DIR=/etc/MIRAiE/server_signing_keys
  sudo mkdir -p "$CERT_DIR" "$SIGNING_KEY_DIR"
  IOT_OK=1
  for f in AmazonRootCA1.pem server-certificate.pem.crt server-private.pem.key; do
    sudo aws s3 cp --only-show-errors "$S3_BUCKET/alert_server_iot_certs/$f" "$CERT_DIR/$f" \
      || { IOT_OK=0; warn "IoT 証明書 $f を S3 から取得できません（IAM ロールに s3:GetObject alert_server_iot_certs/* が必要）"; }
  done
  sudo aws s3 cp --only-show-errors --recursive "$S3_BUCKET/alert_server_signing_keys/" "$SIGNING_KEY_DIR/" \
    || warn "署名鍵を S3 から取得できません（IAM ロールに s3:GetObject / s3:ListBucket alert_server_signing_keys/ が必要）"
  sudo chown -R root:apache /etc/MIRAiE
  sudo chmod 750 /etc/MIRAiE "$CERT_DIR" "$SIGNING_KEY_DIR"
  sudo find "$CERT_DIR" "$SIGNING_KEY_DIR" -type f -exec chmod 640 {} +
  sudo -u apache ls -l "$CERT_DIR" "$SIGNING_KEY_DIR" || true
  [ "$IOT_OK" = 1 ] && todo "Laravel の .env に IoT 証明書のパスを設定し、sudo -u apache php artisan config:cache する
       MQTT_TLS_CA_FILE=/etc/MIRAiE/server_iot_certs/AmazonRootCA1.pem
       MQTT_TLS_CA_PATH=/etc/MIRAiE/server_iot_certs/
       MQTT_TLS_CLIENT_CERT_FILE=/etc/MIRAiE/server_iot_certs/server-certificate.pem.crt
       MQTT_TLS_CLIENT_CERT_KEY_FILE=/etc/MIRAiE/server_iot_certs/server-private.pem.key"
else
  warn "EC2 に IAM ロールが付いていないため、IoT 証明書・署名鍵を取得していません（IAM ロールを付けてから再実行）"
fi

# =============================================================================
step "CloudWatch Agent（個人情報閲覧ログ）"
sudo dnf install -y amazon-cloudwatch-agent
fetch opt_aws_amazon-cloudwatch-agent_etc-amazon-cloudwatch-agent.txt "$WORK/amazon-cloudwatch-agent.json"
sudo install -m 0644 "$WORK/amazon-cloudwatch-agent.json" /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
if sudo /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
     -a fetch-config -m ec2 -s \
     -c file:/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json; then
  sudo systemctl enable amazon-cloudwatch-agent.service
else
  warn "CloudWatch Agent を起動できません（IAM ロールに CloudWatchAgentServerPolicy が必要）"
fi

# =============================================================================
step "httpd 設定の確認・反映"
sudo apachectl configtest
sudo systemctl reload httpd

trap - ERR

# =============================================================================
# 人間がやること
# =============================================================================
todo "GitHub に ssh 公開鍵を登録する（サーバ名 $SERVER_NAME と一緒にメモしておく）
       ----- ここから -----
       $(cat ~/.ssh/id_ed25519.pub)
       ----- ここまで -----
       登録後に確認: ssh -T git@github.com  → \"successfully authenticated\" が出れば OK"
todo "再起動する: sudo reboot
       （apache グループ・ロケール・swap 等を確実に反映するため）"
todo "再起動後にチェックスクリプト (setup-ec2-al2023-check.txt) を実行して NG が無いか確認する"
if [ "$ENV" = production ]; then
  todo "Laravel を配置する: ~/bin/skyfish_setup_production.sh（/var/www/production 配下）
       配置後に ~/bin/laravel_shared_perms.sh <Laravel のディレクトリ> を実行する"
else
  todo "Laravel を配置する: ~/bin/skyfish_setup_dev.sh（/var/www/dev 配下）
       配置後に ~/bin/laravel_shared_perms.sh <Laravel のディレクトリ> を実行する"
fi
todo "MariaDB にアプリ用のデータベースとユーザーを作る（root は sudo mysql で入れる unix_socket 認証のまま）"
todo "必要に応じて設定する
       - vhost: /etc/httpd/conf.d/vhost-*.conf（Options に Indexes を入れない）
       - キューワーカー: /etc/supervisord/conf.d/*.conf（user=apache）→ spu
       - スケジューラ: sudo crontab -u apache -e に * * * * * php /path/artisan schedule:run
       - J-ALERT の SMTP 受信サーバなら Postfix（setup-ec2-al2023-setup.txt の「SMTPサーバと一括配信システムとの連携」）"

echo
echo "============================================================================="
echo -e " \e[32mセットアップ完了\e[0m  環境=$ENV / サーバ名=$SERVER_NAME"
echo " ログ: $LOG"
echo "============================================================================="
if [ ${#WARNS[@]} -gt 0 ]; then
  echo
  echo -e "\e[33m■ うまくいかなかったこと（確認してください）\e[0m"
  for w in "${WARNS[@]}"; do echo "  - $w"; done
fi
echo
echo -e "\e[36m■ 人間がやること\e[0m"
i=0
for t in "${TODOS[@]}"; do i=$((i + 1)); echo "  $i. $t"; echo; done
