#!/usr/bin/env bash
# RhinoMail quick installer for a Linux Docker host: email server (docker-mailserver) and webmail (Roundcube).
# Safe to run again: it updates the install and keeps mailboxes, passwords, keys and settings.
#
#   curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh | bash
#
# Optional settings, remembered for the next run:
#   MAIL_HOST        name of this server (default: mail.rhinopctec.pro)
#   MAIL_ADMIN       first mailbox (default: admin@ your domain)
#   MAIL_USERS       more mailboxes to create, separated by spaces, each with a random password
#                    (default for rhinopctec.pro: support@ and ralph@)
#   MAIL_PASSWORD    password for the first mailbox (default: a random one, shown once)
#   CF_API_TOKEN     Cloudflare token with "Edit zone DNS" permission: gets a trusted Let's Encrypt certificate
#   MAIL_TLS         selfsigned (default), cloudflare (default with a token), or http (needs port 80 open)
#   MAIL_RELAY       send outgoing mail through a relay service, e.g. smtp.example.net:587 ("none" turns it off)
#   RELAY_USER, RELAY_PASSWORD   sign-in for the relay service
#   WEBMAIL_PORT     port for webmail in a browser (default: 8895; "none" turns webmail off)
#   MAIL_BRAND       name shown in webmail (default: RhinoMail)
#   MAIL_LOGO        logo for webmail: a file or https:// address of a square PNG, up to 256 pixels ("none": RhinoMail's)
#   MAIL_INBOUND     receive mail through Cloudflare instead of an open port 25: the tunnel hostname that points to
#                    port 8896 of this server, e.g. rhinomail-inbound.rhinopctec.pro ("none" turns it off). See README.
#   INBOUND_PORT     another port for that (default: 8896)
#   MAIL_FORWARD     also send a copy of incoming mail elsewhere, e.g. "info@example.com=someone@gmail.com", separated by
#                    spaces ("none" turns it off). Needs MAIL_INBOUND, and each target confirmed in Cloudflare. See README.
#   CF_WORKERS_TOKEN Cloudflare token with "Edit Cloudflare Workers" permission: installs the Worker (not stored)
#   CF_ACCOUNT_ID    only needed when that token can use more than one Cloudflare account
#   MAIL_DIR         install folder (default: ~/docker/rhinomail)
#   e.g.  curl -fsSL <url> | CF_API_TOKEN=... bash
#
# Using a Let's Encrypt certificate means you accept the Let's Encrypt terms of service.
set -euo pipefail

IMAGE=ghcr.io/docker-mailserver/docker-mailserver:18
CERTBOT=certbot/dns-cloudflare:latest
WEBMAIL=roundcube/roundcubemail:1.7.x-apache
PYTHON=python:3.14-alpine
NODE=node:24-slim
WRANGLER=wrangler@4.177.0
CONFIG=/tmp/docker-mailserver

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# Print a remembered setting (empty if there is none)
saved() { [ ! -f "$dir/settings" ] || sed -n "s/^$1=//p" "$dir/settings"; }

check_docker() {
  [ "$(uname -s)" = Linux ] || die "Run this on your Linux Docker host."
  command -v docker >/dev/null || die "Docker is not installed. See https://docs.docker.com/engine/install/ and run this again."
  docker info >/dev/null 2>&1 || die "Can't reach Docker. Run this as root (sudo -i), and check that Docker is running."
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is missing. Install the docker-compose-plugin package."
}

check_existing() {
  # The container name is fixed, so a second install elsewhere would collide
  local owner
  if docker container inspect rhinomail >/dev/null 2>&1; then
    owner=$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' rhinomail)
    [ "$owner" = "$dir" ] || die "RhinoMail is already installed from: ${owner:-an unknown folder}
To update it, run this again with MAIL_DIR set to that folder."
  fi
}

is_running() {
  [ -n "$(docker ps -q --filter "label=com.docker.compose.project.working_dir=$dir" \
    --filter "label=com.docker.compose.service=$1")" ]
}

check_ports() {
  command -v ss >/dev/null || return 0
  local port ports=()
  if ! is_running mailserver; then
    ports=(25 465 587 993)
    [ "$tls" != http ] || ports+=(80)
  fi
  if [ -n "$webmail_port" ] && { ! is_running webmail || [ "$webmail_port" != "$(saved webmail_port)" ]; }; then
    [ -z "$(ss -Hltn "sport = :$webmail_port")" ] ||
      die "Port $webmail_port is already in use. Pick another one for webmail, e.g. WEBMAIL_PORT=8899"
  fi
  if [ -n "$inbound" ] && { ! is_running inbound || [ "$inbound_port" != "$(saved inbound_port)" ]; }; then
    [ -z "$(ss -Hltn "sport = :$inbound_port")" ] ||
      die "Port $inbound_port is already in use. Pick another one, e.g. INBOUND_PORT=8898"
  fi
  for port in "${ports[@]}"; do
    [ -z "$(ss -Hltn "sport = :$port")" ] ||
      die "Port $port is already in use. Find the program with: ss -ltnp 'sport = :$port'  (on Debian, port 25 is often exim4)."
  done
}

# Prints the width of a square PNG of at most 256 pixels, and fails for anything else
png_width() {
  local b
  read -ra b < <(od -An -v -tu1 -N24 "$1" | tr -s ' \n' ' '; echo)
  [ "${b[*]:0:8}" = "137 80 78 71 13 10 26 10" ] && [ "${b[*]:16:4}" = "${b[*]:20:4}" ] || return 1
  local width=$(((b[16] << 24) + (b[17] << 16) + (b[18] << 8) + b[19]))
  [ "$width" -ge 16 ] && [ "$width" -le 256 ] && echo "$width"
}

# Keeps the logo given with MAIL_LOGO for this run and later ones
save_logo() {
  local new=data/webmail/logo.new
  mkdir -p data/webmail
  if [ "$logo" = none ]; then rm -f data/webmail/logo.png; return; fi
  case $logo in
    https://*) curl -fsSL --max-time 60 -o $new "$logo" || die "The logo could not be downloaded from $logo" ;;
    *) cp -- "$logo" $new || die "MAIL_LOGO: cannot read $logo" ;;
  esac
  png_width $new >/dev/null || { rm -f $new; die "MAIL_LOGO must be a square PNG picture of 16 to 256 pixels."; }
  mv $new data/webmail/logo.png
}

# Unpacks branding/logo-128.png or takes the saved logo, and makes a browser tab icon of the same picture.
write_logo() {
  local out=data/webmail/branding size width
  base64 -d > $out/rhinomail.png <<'LOGO'
iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAAAAXNSR0IArs4c6QAAAARnQU1BAACx
jwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAADgoSURBVHhe7V0FdFTX8w7EHXcppYVSrLhUgUIp
xZ1ixaFoaYFS3N1dCwQIGlwT3D2QhOCE4IUK0GLJ3u9/vtncZfOS0IQY/f0z58yJ7Hu7++58M3fu
zNy5NjYJQAAyhIWFVVNK9VNKzTeZTAdMJlOAUor8QCn1ewq/EXPs9DgeArBIKTUwLCystlIqs1EO
SUpKqXRKqeYAVimlfkMKJSkppR6aTKaN4eHhbZRSmYzySTSitiuleiulrhi/VAolDymlQpVSg5RS
2YzySlAKDw9vpZS6ZPwCKfR2kFIqRCnVGYCdUXbxIpoYpdRa4wem0NtJJpNpF4B3jXJ8I1JKFVVK
+Rs/JIXebqKlfvnyZXmjPONEYWFhNU0m0z3jm6fQf4b+Cg8Pb2qUa6woLCyshslkeml8xxT6b5FS
ihw3ELx48aJwytLuf4eUUo+UUuWMco6WlFIZGXgwvkkK/bdJKXUNQC6jvCMRAFul1AbjzSn0v0Em
k2mPUsrZKHcLKaVaG29Kof8tUkr9aJS7UERoN9R4Qwr9bxFDyE+fPs1plD8B0Nt4cQr9b5LJZBpt
FH76FO3//0MRVuCVQ6iUamm8KLnp77//xuPHj5OVnzx5gidP/o7Cf//9D54+fYrnz58jPDzc+NX/
E6SU+skaAG+V579371588EFBFChQEAULFkk2Llq0GIoWLR6FixcvhdKly+HTT79A1arV0LBhY3To
0Al9+/bHjBmzsH79Bpw+fQYPHz6kuTU+3ltBSqnDAFJz6ZdFKfWn8YLkpAEDBoGrUldXT7i5JR/z
811dPWJkFxd3ODm5wsHBBXZ2jkid2h729k5wd0+DzJmzoUCBQvjmmxro1asPli5dhqCg83j58u0I
riqlniul3mfIt5bxxeQkasxXX1WTgU2fPtN/jtOly4i0aTPA0zOdgIjPkTq1A5yd3ZA1a05UqFAJ
/fsPgK+vn0xzyUnh4eEtaf6HGF9ITrp69Rpy5nwHHh5powzuf5kJCj4TgWBr6yAAKVOmHAYPHoqz
Z88ahyFJSCk1hQBYZnwhOWnFipUySBww4yAmNKfxTCefRS11cnSRn/ybpp3aSyHxe1CrjffGl9Ok
SQ9nZ3cBQ5Ys2dGsWQvs3r3HOByJSkqpzTYmk4nOwFtD3bv3lEExDlhCctq0GeHo6IKMGbOgWPFS
KFv2Y5Qv/ynKlvsYJUuWQeHCHyHve/lFMJzPHeyd5Ds52DsLMGICBOd/+gF8b94XWxDTMtjaOgrg
GjduiuPHjxuHJVHIZDIFEQBBxheSi7isoiCoGcZBSgjOkCEz3N084eLihqpff4PlK1cj4PwFnAsK
RmDwRfndPyAIJ07748Dho9i20w/LV6zChIlT0KVrd1T56mvkzZtPLAUFzPfj+xIQHp7p0KB+QzRq
1ERWCLlzvyuOoo2NHVKlspN7qPXG72TNfJ1Ay5QpK/r3H4jff//DOEQJSiaT6TYBEGJ8IbnI399f
Hp6aYBycKIJ0TyOa5ujgLAOnhRET83Wad77/j736YO+BQ7h45ZoI/WzgeWECgX8HXriE8xcv48Ll
q7h8LQRXb9zE9dBbcv2RYycxd95CWaLSGuj3/aBAITx8+Ls8x4sXL3Dr1i0x6TNnzkbr1m1RrFhJ
+c42NqnhIN85Q4zfmRaBloSW6dChxDPQSqk/6AM8NL6QXDRnzlzY2zvHaGI5YASHbWp75MiRG1Wr
VkeDRk2QJ897r9euDJng6OCCvO/lw/iJU7Bn/0EROLX9zLlAEbwWOH/SGgRfviLCv3T1uuU6/uTr
v/3+J2rUrAN7O0d5fy4Bf+k3EH89fmJ8JAsxcHT48GGMHDkKn3zyeYR1sI1kSSJzRgEKp6lZs+YY
3y5BSAPADNu3gL77ro0MZtTBMDPnWIKjdet22O67C7679wpXrvK1WAPj9Zo5kB8WLIzZ8xfIfaf9
AywaT6H7BwZh45ZtGD9pCnr+1AftO3ZGl24/YPCwEVi2YhVOnzVfTxAQEDv8diFL1uwWMH7+RSXs
3nsQt27fkeeIqMKxsJHCwsIl2NW+fUeJF9AqUOuNQODftDJ87h9/7JXgQaW3CgCPHv2FIkU+kgc2
CpBCp0n85NMvRFA3bt3B1ZBQ7N5/EIuXeUvUMLr7OIAUfsFCRbFg0RJs2rodx06eFjMfdOGSCHXJ
Mm80btIU772XXwRqWRU4uVrAuHWHL4IvXZHrQ27eRoOGTeQ18rvvvg+f9Zuw78Bh3P/tgTyLEQBG
tqbg4GB0795DHEb6CnzWDBkiPwe/F5+fIEhIeqsAsH//fhmEKKY8QviNmzTD+UuXcSUkVARxyv8c
dvjtxk+9fxahRTdtmIVfBAsXe2Hdxs04eOSYCD4o+CL89uxD5649kD1bTvHyaZKNSz7+n6uEw8dP
4vyFS7h19z6GDh8pGkmNpSlft2Gz+AW79uzH8+cv5FmMAo+JrenkyVOoWbMOUqWytfgW1s/CcbGz
c5SoYkLRWwWAMWPGiQdsLQAOgm1qB9SqXQ9Xrt+Q+VfP2dRK71VrJDbPdbv1YPE+Tgm0DAsWeWHt
+o3Yve+A3E/wrPZZjxq16gpwKHgjcMh8Tw76kOEjceHKNRH+mHET5P+8j6uB4SNGw2fdRhE+QXA9
5IbleYzCfh1b07Rp05A2bXoBb0wgGD16bKR73pTeKgDUqVNfHtr6gTnQBT4shJNnzspczbmY5pvz
/rpNW9CjZ68ocz8HjeabjuGcBb+K8AkWDR6v5SssPoNYG8Mg0wrwtezZc+H7Lt1w9MQpmXK4DGR+
Qq/z9Zqf1zM51LpNe8yeuxB37t6X5zEKOTas6ciRI8ifv4C8vxEEdBoJ2i1btlqN3pvRWwOA27fv
iEbx4fSD0hIQENNnzkbIrdsWR4wCWbnGRwT5fr4CkTSYg0UNzZo1B6ZMnwmfDZvE9NOr18KvWq26
CNAYpOHfzk6uMt9+9nlF0fxDx07g2KkzqPRlFckOcg7u+WMvdPy+C+o3aIQSJUpLXIFaSea9FStV
wb59ByzPZhTyv7GmK1euyNIxdWq7KCAgwAsWLIq7d+9arn8TemsAsHHjJpn3rIXChyxb7hPRXJp8
CpAAWL9pi3Cbdh1EC62Fr6NvI0aNxYYt27Bi9VrxFQKCLwhoGjVpBmdnV/PnRAwqhcYwsId7GpQo
WUasCqcIAm7u/IXImTM3SpUqgzU+68US0YfQy0UGjBYtWSqOIH0CvhetxJChwy3PZhRwbJkUEhKC
QoWKCLiMIKB16NKlq9Uoxp3eGgD07dtPHsj6Ae1sHTBsxCiE3Lpjmff3HzoiQqVHz4SRtcXg4FP7
e//8CzZv2yHazmgevfdtvn7o9sOPlgwd79PefsaMmSWv37f/QGzatkPAst13N2rVrgs7O3vR9K3b
dwog+B1kORgQJFbl3oPfsfDXJbKUE089lb34K9dDzMVVRqHGlUkBAYHImjW7PJs1CPh5BN2BAwcN
oxl7eisAwIqaSpUqw8nJLdLDcVC379wl2mat/Rs2b0WzFt9F0n5qNKcLWoUtO3xF+Jz3qa0U3ORp
M/Bu3nzm+H+mLMj9Tl6UKfsxWrVph7kLfsXpc4G4fvO2rAzatusAF1c3ZMuWA4MGD8WuPfvMnx9h
hfh+BNW10JsYPGQ43Fw9BFB0YCtUrAzf3ftw5655N51RoHFlTStXroSdnYNEDyMpiZ0j6tatH+na
uNBbAYALFy4iW7ZckdK/FFS58p+IlumAzeFjJ7By7TpZ0uXKnSeS9nMgatepJzECxvdp7mmueR8F
NnveAvT8qTcGDBqKKdNmiGPI16/duClCnTv/V1T7pqZ8rqurG5o0bYaly72xa+9+C/i0D8I4wJHj
Jy2xAEnkpLbHp59VgO+uvdi7/xAePDQHV40CfRPWxCAZI4fWVoBOrIdHGuzdu89qRGNPbwUAlizx
ElNsvfyzs3PEt01b4OqNUAm/UpBc89Oh+75r90irBVoCDj6FumrtOgnsUJOp/VwxMJzLJSS1nAL1
Wb8R839djF/6D8I31WvKHM/P5zzeomVr/LrYC7v37seBw0cs4V8KnoEnRgEnTZkuQSNOWTpAw1WF
3579EgzavfcAnr+IWzzg35h07dp1mQqMAS9anlat2hpGNXb0VgCgU6cuUdK/dnaO+KFnL1wLvSUC
IHPZRwHTdDs7uYkm8CdTt0u9VwoAGLal+eeanwCgps6cPVeCSEU/Ko48776P9/N9gFJlyqJipcpo
2LAJfuj5EyZPnY7Va9fJ9f5MDAWcF/DQ0WMSiCBa5r0SX375lQBO6gVcPcRitGjRCgcOHcX+g0ew
dbsvTp56tZPeKMg3ZU39+vWXsLH1WNES5sr1rjiMcaVkB8A///yDUqXKRgnk2Nk5om+/Abh2wwwA
ettrN2zCrLnzkS1bTtE8cs4c72Dm7HniG4jpX7tOpgEu/wYNGYZSpcuKtciRMzcaNmqC0WPGYcWq
tdju64c9+w4IU9t3+O7Cpq3bROMpcJp5Wo3DR0/IlFG5SlVZblL4Ev+3dUCuXHkwctRYHDtxGnv2
H8JOvz3Yss0X166bg0FGIcaXSayWom9kPV3ScjKBNmfOPMPo/jslOwCOHz8hmsxBjQQAWwfx5jlH
0/xTM2n+h44YJYjnQ9NsV6j4Jfz27sembdvFOaQl+GXAICnskFi+rYOs23137ZEEzhKvZQKCXr37
onOX7ujQsTM6d+2OXr1/xuAhwzB8xCgMHzkaffr2Q6069SQ2QQBR8Dopw8Gv36Ax1m/cguMnz8Bv
9z6Z+wkA/nz8xJwRNAowvqyJlUPMGVj7AvxeLCSJKyU7AKZOnWZJuOhCSg2A9h2+F0+bADh09LgA
gFaB1kIXXrJih85b8xbfSYFHvnwFzKFaJ/Nan2Ch5nfv0VOidQwQiSDtHMVxI/PzWVNADedrTBtz
XidT+BoArCOoUaM25i1YJFpPk6+FTt62ww8nTye8+bdm0sqVq6KEzPmcfPbfIpJRsaVkB8C33zaT
waWwWEFDjSMI7B2c8U31Wrh0LUTmYg2A/gOHiKDMGbPMch81nUKys3OU9+L63rpARITq6CLAkAIS
RxdkzZZTPo9mnCDi+/B9+RrfT0cXWRZWsWJl9PyxN7xXrsHR46dw6MjxSBqvmfN/6M1b8lxGwSUU
k1hokitX5BgIn5dLxD179hpG+PWUrAB4+PCBJGt0bJvLvi5de5gF4OKOQoWK4kRE5I0pXM7rEyZN
QTpLQaUbnBxdRWi60ufDDwujWPGS8rux0IIAeP/9DzBh0lSJL1CAO3x3Y+NmRgx9sGDhYkybMRvT
ps8SLV+9dj327DsoDuH5C5dx5mygaD5BoIHA1y0WYLsf7t8399QwCi6hWFOVKlUtlpNs9gOcMGPG
TKsR/ndKVgDs3Okr86nW4i8qVBItZ8ydaVhaAoZk6YFzDe6zcZMs8ShEVvOyNqDSl1+hYaNv0atP
X4n9cxXAZd7EyVMl2KNBwM+h+V+3fpNocp269WXObNqsJZo1/06Wf9+1aotWrdsJ8/fmLVqhybfN
Zb3POb9Bg8ZybefO3SQAxNgBtf7oidPiLHIKuHDxsuX5jMJLCNbElDBjAhoAZO496NGjp+Wa2FCy
AmDIkGGW5R+1+Kuq1SXLx5QrNZwx9d59+koiiOtwRvYIkFq16sHF2U3CwVt3+sn/yFwlMD1MELDq
h9k5nSmkdlCol66G4OtqNeS9+b/YMMEoTH9A/481fZ7pZN6tW68hZs6ai0NHT0gQiNvBSEbhJRST
FixYiFSpIofOuTuJW9TiQskGAJY2ff31NxYB8ScjefTkWbXTf+BguLm6I1/+AvAPCJRpgJHANes2
SCDG0ckFP/XuKwkfLvvoI3Ca4GqBASMuCwcOHiZTC8HENfusOfPFccuX/8MowZS4snZC+T52do4y
vdSt2wBbaBGOncTTp8/kOY3CSwgmMRVszGjyO3zxRUUpSI0tJRsArl27Jg6YXs/yYahJBADX8/w5
bsIk0TAGchiFoxVgkofaXqNmbfEZNkckaaxDxvydYV7GAVwjEj/M7W/ZtlMSNzpjaBTqmzKnGLPF
skW5cp9g89YduHL1ujynUXgJwSQun/mZnp6vqqe4j5Hp47hsN0s2ABh3/xAAdeo2sABA5/EZ9+ff
un6PqV3+f5HXMinHmj5zjghcV+1qZvzg5779xWRTS+k3HDh4BD1++CmS85TQzCgdfYYzZwOk8JNk
FGB8mXTx4iXxaawDQnxObkZ99OiRYbRjpmQDQLduPSKFfwkAllkTAJzDac6Z+mVSh8GdfQcPi3aT
+RqvmzhlGkaOHieg0PUC1gBgsMfOzlEGhqsNlm2xWENPO4nBdFypmYuXLMOLiF3ARgHGl0k3boSK
BbVeCpoBUPjtB8DzF8/x8cefRdr9w1XAl5WrinYz38/QL7X++KkzImw6d6wE0okh/p++Ai3Blu07
JVZgDQAWjtKZdIxY03NJudx7Fd55J2+ibzolsBlhfJmIFoCxAD7LfxIAz549R+ky5UXo+stzOmCS
h8s+MudwnYWjwFnNS9amnv/n71w1EDB0/qRQIwIArCH4dclSeW86RwRAvwGDpeonuurhhGROO0wa
vXgZJs9rFGB8mXT9+nXZGBMVAP+BKYCawfW0dQUQtfTDgkUkk8f5n46d9byuBW6t5fybmk9roK2D
fo1+AVcCnPu5ZKS2fPzJ54mu/WROMeU//gwvExEAQUFByJgxKzw8XuVQCIDChYtKa5vYUrIA4PE/
TzFtxixZT2tt5NyZPUcuyfZxWacFbC3wmDg6cNBq7Ny1B+W40TTC0qRJQM//dcznYqpZ7+IxCjC+
TDp48KBov/UeChcXD9lLyC1osaUkB0BYeLgs6VhpqxM3/PLpIhJBLOZkwCcuAIiOCQoWf9SuU9/i
9CW26ddMH6B27bqWZzYKML5MWrvWB3Z2rxSIzCmV7Wjisn0syQHA7lo0z8y5//hT5HAmH4D78bZx
755hCograwC0bd8xUb3+6JhTW9duP1ie2SjA+DJp8uQpUULBBESbNu2tRvvfKckBwL1zFJCu1mH2
jw4ggyl6Kcg9+QkFAOYIdPrYKKjEYHONXlosXOSF8PCEnwI0tW3bXmoCrD+boWE214oLJSkA+AA3
bt0WAVHArMJldo8mU6djixQtJqVdvCY+ADgXeF7KwlhWTkcpKQBAEPNZuJxltpCrHf3cCcUkVlEz
4mht2cwFMm7w8lpqGPXXU5ICgO3RWGNH4VNIutCySdPmEkGj9she+DnzxYmzBoCuyGWZFu/hT71b
1yh8AUBQsDSAmDB5qryntbOUGEzhE8D8udhruRSGhIUl/CqAdPHiRdk9bF1Fpcvo49psKkkB8Ojx
YwScv2gBAJlTAYXF1C7nNOb32b1Dh36tBcpNHizenDRlmphYJn243icgBCxW76uvnzZztmXThlFo
CcVa+JzKRowcI3UCJ06dsTy3UYhvyqR79+5JLQC1P03ajBbLxs/nNrW45AFISQqAu/d/iyR8rdls
u8LwLpcwTNOyxFoHgPR1XO/TZ2j5XRu4urrDxiaVVPIw4MKaf9YMGK0Lo4kMK3P3cHQ7bROKuezj
TwqfNYLMCF5NwGSQJmo+G1hRUTzTZECeXLmQJ2dOAQIbTLVr18FqtGNHSQYAPsj1G6FRTLUGAevt
T/qfQ8WKX8q6nWFevSNIX6ObOE2dMUuqfugE2UWUgTEBw5wAwWQNAqaJaQVYSWwdNXsTFrObJgPc
3NNZGjjQ4WNYe8lSbxE+q4x27torPYb1c8eHNe3btw958uSVFUa6dObvUq9iOWTOlEXiG46OrnGe
/0lJBgA2TggKNm/TMgJAC5gC5zUdOnWWUuyLV69HuY4AYGKIuQE6WyzmpANJH4IWhBFBaxDo9DBX
A8bNJ3FlD09qXW5UKlcS7h7p5P04dbEaiMyyMGr/Gf9zluc2CjQurGnevPnw9EwrVoz+jJ2TB+pW
KIvqn5aCk2saCW+/+24+3Lp123JPbCnJAMBiSWq4UaBGEOidPDEBhVrN0C/DxSwOYXiXgqB5p2nk
Js+ACKHrezg1EBglSpSJsv8gNqwjiDapnPBLh8ZYOKgjbB3NBabckXTw8DEpDRft99uDP//8S57Z
KNDYMmAW/rNnz9Cz50+i9QzzZqSv4Z4O77/zDsZ+3yjiu9H8O8iy8E0oyQBw6oy/VPTEZmnHa153
HbWaUwQBMG/hIkmK6AZL9A3ad+gkgSbre1hWxuCMXSxrAWhiaS1s7V2RgV52mgzIljU77h1cDK9B
HeDgzGbRntKfYMvWHVIcyvrA0/HUfk3cL/nll1XEJ9IVzmnTZRTtn9qjKRpW/hh2Tu4RVUlp4OfH
g0LjTkkCAC6HuBPHmLF7U6aVYJyfBaKsENKbOik4evvUFtYRXL4eYrmHgOA0YGf7egCw4pjmPZUd
O4C4ona1ipg58gfY2jljxrBuwPUtmNmzGZxcPC2FptxpxFIz864g8/Yso2Bjw5qWL/eW/YrWgR6C
0MbeFW1qVsDa4d/DxS2tAJTTQpUqX1uWnHGlJAHA73/8IXv66JAZCzfehPkeev8/LUHT5t9ZAEBN
ocmsUauOxAq0JeHvLDmnw+jo7AkbWxfYObjBwckd9o5uouk2ts5IbeeCzJmzot7XX2DD3MHAw/3o
2KwWqn5WBrixE08PLMDU7t/C0cUTnmnSixBYTs6lH+f/4Avmc7WNwn0da+ISj2cO0KRzSckGFnr/
g72TB4p9kA8Xlg7Bl2U+gr2zuV0tn3vNGh+r0Y4bJQkALly6JNrKCh8jAF5n6mNi3sPCEVYKMXPI
WkLrqBitAAeNhSLSAzAgSH62bNlGdhx1a1kX3do0wNcVPsYX5Uvhy0/LoF61CujVriG8JvTGJd95
wJUtwKND2L5wOMoVL4y7J1dAXd6Me5smYmT7+rBzMncz4cqCZWl0ArnHYM/eA7LfUZNR2NEJnsQD
JgoWLCxTmOyQSpMBHp7pkTVLdji7srQ9E47N6YuFfVshtaPZj+F+QLbVj8/5A0kCgCPHjktxBkOz
1gCgYN4k5s/rmesnAAiEzz6vEKm4hEwtGjhkmOwu5rQTeOGilIVzTp3UswVwxxe4tg0vzq9HWPAG
4OpW4MYOM1/eDFzchIDtc9CqYTUE+84FQnfiz4OLELpqJHo0+hq2jh6igQzATJo8TTqE6e1hBw8f
xZ9/xa4o49Kly2jR4jvz9rSI5tXOLmZwtWn4DXJmzyEAWD64I26sHon87+aBs1tapPFML+CL604g
IyU6ALhPnlq6eOlyqdXXAKBQ2K713/wCCpuv68AQmVFC+gAM8nA5WKhwUctWLkduAqHJtHM0t5YL
uSH30G/o/sOP0ri5bKECCFkzBmH+a0TQ4YHrEBbgg5fn1uLFubV4GeCD5wE+2L1kFG4eWCzgCA9a
h5ANE3HNezhqfVFGnDENgIlWANAg4GbUgMDzuP/bb/jn6VO8DAuTefrFC7O23r59F8OHj5RqZS5h
KXBarVS2LsidIydWzeiPelU/hy13/Q7oiLDdM9C1wVewcXATf4CJHzaXjC8lOgDu3f/N0rSBQNAx
fpZ88f9cnr0OAAzuMKJHoLAkjNMIf7IUjI4eN4foOj8Kvq5HGuThNilWGH1Y2LK1jJ85ZtxEuLmn
lfl74c+tcHfDBDw+tgzhwRvxIsBHhK/5+dk1AC1D8AaEB63HX4e9EOw1GP4LB6Dg+3ktThgBMGXq
DBy2AoDeN8hVwbadu6QYlf0DzvgH4PiJ09J5nNFJLlt5P7We5t7GxgEVPymNkENe+KldQ3l91qAu
eLFnFjaO7izLUU4NtBTFi5fEgwdx2wgaHSU6AAKCzmPJ8hXisHHZRqFSGxmnp1WIzi/Qms+AD++h
qdfM96Hms1ScWcMZs+eKJ+6aJj0ypc+Ea7a2mOHsDBtWyLh6wGuZt1QInzpzVqwFq4NtUjnisxJF
cHnpUFxYOhQP9i5AOKeC8+sjgYDM/784uwYXvUeK9q8e2gluHjxE4tWxMLPnLsDhiA2jRtYNJAmA
yVNm4LPPzNMVu5Jp754OqIurJwb0aAnc3Y0B3Zkcs8Oi8b3x9945uLJ0CD4rUVgcQXMVUIY3bglj
pEQFAB2dfQcOWoRGATCIwyAN/QFW9HIu11bBCAIyNZ8ev7XwvZZ7CzBYN8D/58z1Dpw90yFHuoy4
bmuL8FQ2qOWZBjZ2TrJvkE0e+V6cgrgXkPOtrZMHRnVsiDs+Y3B2QX9cXz8Rj48tRVjgOoSf3yBs
Ct6Ap6dX4soa8zV3fMbi+3pVLE4Y1+eZMmaB11JvEbC14BkXYGiYy8PJU6ajQoUvJQjFZZs2965u
aQWM5Ut+hP1rJwH/HEPvjk3g4e6ObYtG4Z8ji3B79Uj0b1kLqRzczLum7Z3lVLKEokQFAL1hnw1m
b50aq9u20SSzhw+nBd3OxTpyZ8167icQCBbe073nj/jk08/xVdVq0rCRW7jdPdLCIWNmzHV2Bmxs
EGRni/Rp0sPFI60c+BB6+64AgImj7NlzwsHRDZkzZcXOiT1xc/Vo+C/oj4BfB+LKmrG4tW067vnO
xs3NU3HeayjOLhyAy8uG49T8/ngvd26JxhEAnHY4/bBR9N6I3kBcDlLwNP+DBg+T8DSXdNaC5/KR
UcWsWbJhzM/tEcYVx4N96NqiFooWyIcAv/kIO+2NkBXDsHF0F7E2ru5pzV1T+vY3DnO8KFEBEHrz
JrxXrbWYbAqbKVyGZmn6+TfBwdcJjJhAQCYICAYCZ/mK1eg3cDDezfu+ePV6YOkD5EqXET+6uaOW
u6ec4EEHi1lD1hnS3yCI2BmEpdt2ju4o9mF+nF04ECGrRuLcokE4t3AAzi4g9xcO+HUQAhcPxt11
4zCwdR2L9pMpWGbnuGX85OmzAoA5cxfITuP33v9AhE5zr78f53A6eW5uadG2SU1c3L0Q+G0v/jy3
Fl2a10KXFrXwJHgjws6uwkWvwQhcNBAlPswPe2cPEX6bNu3iVO8XG0pUAJz2PysaS+GT9bKNwqQT
SCeOwtcg4JxP/yCm6YD/5+t0AulQckqpWauuDDTNI2PlHukzwyZ9ZrhkyS47Z0oULyVbwflZBB6n
Du4irvp1dYkJpHZ0w+cliyJg8WDcWD0KAYsGi8Ct+eqKETgyqy9yZc8hTqQ1AGja6QNwS/lHxUpK
YobC0ptPRfBpMiCVnTOcnD1Qt1pFHFgzCQjdAVzbiocnvDF7WHdsnDcEuLMLz8+swvklgxG6eiRa
fvO5mH46fWXLlsdff5lzDAlJiQYAU7gJvrt2W8w/2egH6HCuBoe2EFrQRgBo5mt6pzB3DbXr8L14
07oXAHcCsx0M272x+ZPuMk7gcenJ77BqjY8c8kAQMMRatmhBHJzRB3fXjUXQkiECCAo/2Gsobq0d
jfqVyov202mzjjfQg7feIay1ncyQsk1q7k1Mg7rVKsB32RiJPeD6Nll2kv84ugyPTq2UKOOzUytx
ftlQ3F4zSpI9XGrymdzd0yaY02ekRAPAX389snjwGgB6GqAQtLlnVk+DgADh7/Tuddg4piWibhvD
+zZu3S69g7gskxBqxCaJtu064tCRY5bP0jEF3Waey1CWjdMjt7Gxxzs5c2Ju7+9wa80YhKwaJUC4
t34chrWvbwn8WAufzP/pDa4UutTmuXjKHM9cfatG1bF/9USz4EO2IzzQBy/OvlplhAX6QF3YiGen
V+LC8uEIXTUCq4d3gieTPB7mHoRso5tYlGgAuHzlGpatMAvVCACab+3ccSrgVjAChQLR1/Bvev/6
dI/ogMD/05fgZ7BPwJjxE8Xs6ymBVoEdwnivbhmrQcAVBEHAKYlJotzvvCv+Qmp7F9SrWB7bJvyA
hxsnYEHf1iIId6tt2NZMi8AEEqcG5hLoXH5U6EMM69kKwX7zIkz9NoQzzmAleAsAgtbjmf9qXFjB
ZeZQHJjRW4DIPD+f4/PPK+LJk9jv9IkrJRoAjp04icVLV0QSvvU0wOCOFgaF6b1ytVTu0EljQ0he
qy0DhUWgRDct6FIxWhtaE3r53HeoO3vQLPf44UcBAAtFtCUg+OhLEADrN2/F/IWLZcmYOUt2cSzd
3DxQ87PSyJ4tu3jgxiNcJAjkllayhkwg5c6ZCy3rf431c4fgCSOMN3dKSDnMIHBjjOHp6VW44D0S
l5cOwblFA1GyYH4x/QRv9uy5cfbsq/RyYlCiAIDJCb12NwJAC5Y1+1qgNNHU9J69+kgWb/S48ZaW
8LyeASM6cXqLuNFJ1IEk3RmEm0U7duqC/B8UFAfKXGdYVXoHyWdG3K/fi1MJv4/vnr3Sj6Bdh04o
XLQEnNzSyTyuTTujdcweUtMdndzxXp48aFrnK3hN7INbB5cAIeZcgoomoGRkRh//PuGN4GXDxOO/
tGwoKpcphtQO7HBmrjZiWjixKVEA8NuDB2LOYwKAjgpy8Mk0zXTSDh49JuVg7u4e0vxh1Jhx2LBl
q2g27yFzLa9zA9Yg0I4jLQuBwtgCp5ZRY8ej0/ddJWPIJpPymYZ7CQQNIr4Hy81ZUs4DLG1SOYjA
Ga3LkjkrPi1bAr07NMaGeUNw/8hScegkgXRxkzh1RkEbmXkGBpj+PLQYgUsG46LXIFxbMQJ1KpSF
jb353CMmsnhoZFJQogAgKPiChH+N878RBJy/tRWgQLk64LYwBneYFqU3z2DPnPkLxaJoa0Afwnr6
sGbtW2iQ0PRToCw65U/j9cZ7+ZPg4XFxzi4eKFogP3p1/BbeU/vhws65kj2UeT1kO3BhY6yErpnz
PZlBpnML++Pi0sG4vnIEGlf5GKnszc4rkzxs9PTyZez7/MSHEgUAByKCPEahExAaFHyd8y8HXZt0
/uR8TC+dlbY031ymMZDD6YGCp2XRILC+NzrWFkaz8XXjtXw/1hBwCilarBRcnF2xd0YfIGgtcMtP
tN0UtM4s0GgcuphYwsvBG/DPKW9cWzce/vN/weVlQ0XzG1f5xKz5Ef2RaXV++83cazApKMEB8PTZ
M6yPKNYwCp/OHwdXh4ApSC4J9VzMqYAmftCQ4ZY0KZ0hZsV4cli9+o1kibh63XpLejk6x/BNmN+B
Zp9T04hRY5Da1glVyhYXDQ38dQCu+YzD46NeosHME1CoLwKiClszTT2ziLz22ZlVuLNjJoKWDIb/
/H64tmI4Li0bFmH2XUX49PjZH/Hy5Vd9BpOCEhwAPDmTQjaafx3kYXqXDhcDOLyOVoAC0BG+/gMG
yxqecXYWSmzZsgWTJk2WdjJ05tgYclVEFxECSUcPjQKNKxOABBe/D/cYSI/CZtUlCBS4eBDOLuiH
AAJh3Xg83LdAkkQvrRJH1kyQPD+7Fo+OeOHW1mk4v3So3H/u1wFS1EFvn+Ci5tPs0+FjTuHUqVPG
4Ux0SnAA+J8LiBT+tQaAjvfrdT01XreC4e/TZ80Rc8/B5yYIvc2J8e+58xbIYIlHX7mqOIbaohBU
0fkDsWVqPyOL/J4EFrdY2aSyx/SezXBzzSgBADlg0cCIHEE/nPcaIlnCm1um4O7Ombi/aw7u+c7C
7W3TcX39BFzwHiGA0YIPWDQIt31G4+DM3ihV6AMJ8XJpycAVrd3evfuNQ5kklKAAMCmTaLdXNOaf
P43FH3pupgCY5GHQgwKmAEaOHI3vv+8sO2wIhAcP/8CGjZsjztm1QaPGTaUglMBinCA+VoCfzwIT
fsdFS5bJeYO2Dq5Y3K+NaKwGgDUTDHTkKOCo3F+Erq8978Vk0lip5n03Vy7ZUyCl5p7ppGH1jh2+
xqFMMkpQADx99hQ+r5n/6eUbNVV76zy0mabf3d0T27fvkPdj39v2Hcz73fzPBsDXbzeWLvOWXTK2
tvYS/qUzyPeP7r1jywQA34fWhCsOBmDsndxeC4DYMLX+8vJhovnjujQ2b+FyMR8Jqyt6E+tU8NhS
ggIgMOg8lkf06o0OAAz2GIUk6++AIOnkQc1mcuX8+fPyfo8fP0Hdeg3kgAS2Plm4cDH++Osxxowd
Lw4iTSdLwhgkio8VoBXilEIA8CyhnLnySITPOAXElUNXj5IystY1KsgmDoaUrSOKdPw6d+5iHMYk
pQQFQFeewNGps0UrrUFAq0AfQAdcrAefZwI0aNAEmTNlkzmR3bhJbITAlqvpM2RC7VrmnjvcdnXv
/gM5BIKA4aYQLh25PKQv8G/LPSNr/4PeP0HK70pvnPV5fZrXsDiBsWVqfbDXEDH5W8d1R+nCBcTZ
Y1GHMZxMR5dTWmBgoGEkk44SDABsUFyiRClky54TS1e8SuxopmPIVUB0Wsq9gDyQoVv3ntL7lo4g
j001V9G+kJRuwUKFcejQYctnnTx1RraEOTo6YeSYcVi7YWOM9YWvYwKAwKHzR9BydVLlq6/FwlT/
pBRCVo1A0JKogo6JWVjCpeOQtnVFyCzmkG1dEY2l+bs1CNjivWfPhD0SPi6UYABg0oJo5namps1b
SkDFaAF0UahRSyk0rum37/RDzpx5zEuw3j/L+9IJ/POvx7JbuGLFSnj06DGeP38Ok0lh2LARci2D
RowNcBp4UwDo0DWtF4+jT23riOxZskt27or38CiCtmZq/cVlQ3F33RjsnPiDJabPPAKnNOb0KXwe
S2duVPEKBKwV4BLwxo1Xp44nJSUYAObOnS9zmhwAkSYDxk+cHGUq0LUA0QmJuYDL129Ifp7ax+DI
qVOn5b1/f/g7bt6+i+4/9ESvXr3lf7QCISGhYq7t7R0wbOToN2ovx2utq5MIBH7PvHnzS40Ay8Ao
2IAYBM/qHU4T9PR/blFdzDy9/PSyh9/c+IoZydmz5+L48eOS6LHu8E1m7H/EiFGGEU0aSjAAtG7d
VkKZfGie5UfBcE5dE3GWnwYAq4Biqv1j5Q7PAuD9tCSVK38l2v7ixXOE3AhF8MUrctQrD5omcXfV
+AmTLNk+Ai6uqwECgAkk6+AVl5fcScwI5Pvv5MbpBf1x2XvYK8EvHiRRvdA1oxCycoQUkRQrkE/W
9qwb0F4+izl4to/1Me/16jWM0t2LDR4//LCI5aCJpKQEAQCrf4oUKWapgyPTGjBqx9y+nl9pYjnH
Mv1KX8CoqQQGI3s868+cxrVFnz595TP++OMP6QXEfXg5cuYSH4F09dp1OcWTlod7BAiA6CxMTEyw
EAAEqwYAwcCoINu9ElwsBadTR+Gb6/VGSc3eyqEdJaLn4Owpyzs+t5R7u7hLPULVqtURGBQcaax8
ff0sFcJ6rAgWKs/MmbMjXZsUlCAA2L//gDyQsRMXB4F9/ziYZG0FCAgGXnQMQAuDgqM5Hj12gqWi
hwMzfbr5IKQzZ89h6LCRcppIs+Yt8TiiKXKfn38RQbEEjKCy7hX0bxwdAMh0Khf8uljOHaKJXtK/
LR5tnYhrK4djxZAOUizC8nC9Rcxc/JlermVwh2cU3733KqmjN4MyqsmDsrW11GPFFm8sIbfeWJoU
lCAAGDt2fJRz7DSyifYyZctbMnjaIeTfTPFqwfOnno/pQPIEbwKIIGD/Gw0CTgn/PHuOvr/0R5cu
5jX0seMn4O7mKZaDAFu7boOAwCjs6DgmAMiKYMs26UeUMVM2ZMucCcPa1UO1j0vCxT2t1Aial3av
gjo8nYQHS63x2YDbEaeHk4w7gnlYhu71o8eKCsT3WLFileW+pKAEAUCdOvVF0NbCt2a+xr7A4ydO
kaPduRrgAOsCUJZ06fyAXhGsWb8B9Ro0gr29udqWGsOVgc4PcLNlhw4dMWbMWPm7eo1aSJcuA76s
UhVDho2Q8wKMwo6O+ZmcNowA0MyC00lTpyNj5hywSe0MB9m5axY8n002fdg7SeNGHmF78NAxBAVf
hFLRdwklsZkzw93WW9r1OFWt+o3EP5KK4g2A27fv4L338r22AxfRzcpbakqTpi2waMlS0X4KX+8J
4BKOmqg1ktMEo3NNm7WQbBkHms4TzxlevXp1xJ54JYcp79ixEz7rN8jhELRELPI09hmMiXkNAai1
3ggAWgF2N+Hnmlvami0bf+cOZB5czWlJDo8+dFSqkPV+faPwrXsCTJ8+I8oh0DpWwOP0koriDQB6
5PzS1k6Nrs3Xvfk5J/J/qVPZyVydNUsOOY+P5/xR0HS6uE+QgOA0oFPD/D9r/Hr/3E/avHFK4Gdx
4LjK+Omn3hg9eizKlfsY37Vqg4yZsgpYfu43AHsPHsK5aIJORqbFoeNpLGChReDScNDQ4dJ/QD+f
3t/H3b39+w/Crt37ZCsY9wP6ybnBZgtlFLwRBA8f/o733vsg0qkpZFq6Ro2aGEY58SjeAPjll/6R
Dn4g0wuuXbuemDlW9BQq/BEGDx0uS7jSZcohZ853RJAUarXqNaWdKwedMQKttTpFy2Xkuo1bpNqX
B0XzGDm2li1cpJjsoCWgqPX67AHuzBkyfKTk9Y8cO/GvKwKCTbebiQSA1WtlqjJv405lfi4ePVP4
I4waM152/VLw3ASqt4KzFoJkFLiRNfHcRL63tTNIR5JTDE8FSwqKFwA4V1WqVCVSdw4KgcLg8ayz
Zs+TeY4aU6FiZVlfM1jDKWDmnHmYPG2GtH2NrnuIBgF/7ty9B+s2bZYpgRlAVu2yOxjrB1j9+9FH
JeQ7yC4aN0+pKKIXryOPMU0FXHbS/NP0RzL/q8xbz/ldy3/8qWi9tnI8ddT/XJDsA9RnB2/d4Sfb
zzUZBR4dkxj949Z24/RJQHfq1NlqpBOP4gUAtjLLli1XpGNYOEj8mw2fA89flD1zNP00bcVLlBZT
z4Gl6aeAWIYV3alfmvWUwNUBaw22++3GYq9l4pgxarcpwpfo2qNnhAk1+wBcceimFHwP6/fX70nn
T0f+KHhOOYxTcNohKJu1+E4OsqDm09H7pd9A2QhqbATB3kB//PGnjIlR0DGxpm7dusuUZm0FOH45
cuSS9jGJTfECwJIlXlG6b1JT2ISBbVK4N55NFL/5pqaAgF09GbQZO36ipfiSVoEAiC4wZM3UYp1I
YlqZ0wUtgq494MqBPYFofbg7l+/L/xMEFCjvIQj05xB4/HwtfF5DIHH9zqPlcmTPJc/G4+UJap5a
TuGzIaQRANt9d+PBw1dDaBR2TEw6d+6chIeNZxnRCvTrl/il4fECQKdOXeSLWn9xCf7UqI0jx0/J
ABEEPE+XDaDpK+jt0sz/6wARBcEpQGvm64DA1/RykT9ZZaSFTcvyVdVvULbcJ5YDKMkUMp06WgMC
j5/J/+ntaPQB2D6mTJny4t0TqDTLBDanuEWLl+LYyTNRhK+ZFmDv/oO4c/deJO3WZBS8NQBI337b
LEp4mIrEpfNdq3hCYpAAwGQyhRpf+DdixKpkybJRWq8SANamkhpCEOw7cFjO1qVTqBsmcGk1boI5
aURBUDDUbJp7ra06WkjBG5nXMODDJZ8cHr1+oxwkmTfv+9KznzuANQg4x1PoWvD8m/dwKvq2WQvR
QPor2prxb+4z3L7DDydO+UcRupFpBWj1jh4/Kc0iOSXEtnkjd/5qxdDjaN4g4oiJEycZL09Q0hbA
XIITB6KXynkrukML6LWfDQwWEJB5esZpf3b7voSBg4YiR8535Fo+NH9yjz9PC6PWUiBaK2mm6aQR
EDq0S8HrYlK+xmt4rRSIrvGRrt1sGdO330BL5NHIFD7X9yz/KlmqrMzBBLL1PKyjmD//MgDnL1y2
PMvrmM/JDiEHDh+TvkD+rHW4ck1Cwo8e/23pEBYdNWjQKEobWyoKm0ExBZ5YpJS6QwAcM77wbzR1
6rQoX5hLGBZpsB9fu/ad0KZtBwvzKPf2Hb6X4gcmWfReft5Dq0Hg1G/YGFOnz5S5nXMyc/wr1/pY
gkLUWNnMuWmLuVk09whElIjTodQbRHl4IqcBRvF0lY+FV6wSYDBdTaBwGUlN5z3GeZjfkT4Ln4V5
Buvn+Tfm83IcWrRsg+YtWotfwr/5WseOndGlS3c5x7hXrz4YPGQYatSoFcWaahAuXrzEOPwJRkqp
CwTAauML/0act/RBCdF9ab5mzfSi9e+6sbO+R1sS3sff2fGbbVzGTZpsOTx65dp1lnOE+b9ZEctI
CnLCxMkSs6fnTjDwBG2CU9cIWAOA/gIDUFmy5rDUFR44cBCrV6+NYob5XfhdGfEzPk9smM+sWf+P
34t+E/0hbgPj3K/bxVmPiWZOSxUqVHqt9YgPKaV2EgAjjS+8jpi3pqdvXL8mBNMiUBB8cAqDJdpF
ihZH6dLlUKp0ORQu8pGcNEbBsdqG9+jphH/z9FE2f2Iwir4AYwVbd/qJ1vPnnPm/ilansrFDhoyZ
sW3bNnmmJ0/+lq4ixshccjPHgJZh06bNRjEkCCmlZhIADY0vvI4Yq+ZJXMb0b0KzxBTc01jO4+ER
sLoVDIWuj2hjGXfz5i1Rs2ZtsSK69o7XZsuaQ/IPffr2Q+u27aX8ihrI15YuXR7pucxZzdd3E08O
puWoU6detCuM+FJ4eHh7GwC5TCZTrE8bYgjTnM6M2jIlqZnC1FXEpAkTJpkTNfbOAhCChcs6WggO
JM0uc+9MxhgpNDRULI51YcvbwAQ7FY7HxSYkKXPKsgQBkMpkMu02XhAdMdOlD3diRSuBkFzMuZPf
w9t7RaTvuHXrNim6SJs2vZymaZ5r7eHi4iaxfebjY6KuXRmZ47NF/bzkYwf5TjVr1olXZ3AjmUwm
th9xsCGFh4fHaocCizFZ4Dh+/ARMmjQlWZnaztXI/fv3jV9T8hR07mbOnCXX8fp169ZbQrYxEY9l
nzBhoqy/jZ+XnDx+/EQpiknIiiGTyTRYhE9SSmVXSsW/+3AK/SdIKUUkfWABAMlkMiVPbXIKJTkp
pWZHEj7pn3/+yaGUSvra5BRKUqL2K6XyG+UvBMC8JSeF/mdJKTXGKHcL3b1719VkMiVNOUoKJTlF
5H3SGuUeiZ4/f/4BkwTGm1Pov03M/CmlShrlHS0ppSorpZ4Z3ySF/pvEoI9Sqq5Rzq8lAG92HmkK
vXWklOpllG+sKDw8vFOKJfjvkslExVe9jXKNE4WFhVVRSiXPBvYUemPikl4pVd8ozzcipVQBk8l0
1PghKfR2klIq4OXLl6WMcowXAXADMFgp9fqAegolGyml/jaZTOOUUhmN8kswUkoVVErNUkolXrFa
CsWJTCbTM5PJtEgpVdwor0QjTgtKqYFKqVNKqefGL5VCiUtKqTClVKBSahiAj4zySTJiTlkpVTQ8
PPx7lhgppXyVUtcjAg8pnHAcajKZ9iil5oSHh3dTSpUODQ11NsojrvR/YB0Gv5yA4MIAAAAASUVO
RK5CYII=
LOGO
  [ ! -s data/webmail/logo.png ] || cp data/webmail/logo.png $out/rhinomail.png
  chmod 644 $out/rhinomail.png
  size=$(stat -c %s $out/rhinomail.png)
  width=$(printf '\\x%02x' $(($(png_width $out/rhinomail.png) & 255)))   # an icon file writes 256 as 0
  {
    # shellcheck disable=SC2059
    printf "\\0\\0\\1\\0\\1\\0$width$width\\0\\0\\1\\0\\40\\0"
    # shellcheck disable=SC2059
    printf "$(printf '\\x%02x' $((size & 255)) $((size >> 8 & 255)) $((size >> 16)))\\0\\26\\0\\0\\0"
    cat $out/rhinomail.png
  } > $out/favicon.ico
}

write_webmail_config() {
  local key=data/webmail/key tls_options="'verify_peer' => true"
  mkdir -p data/webmail/{config,db,branding}
  [ -s $key ] || (umask 077; od -An -N12 -tx1 /dev/urandom | tr -d ' \n' > $key)
  [ "$tls" != selfsigned ] || tls_options+=", 'cafile' => '/etc/mailserver-cert.pem'"
  cat > data/webmail/config/custom.php <<PHP
<?php
\$config['des_key'] = '$(cat $key)';
\$config['product_name'] = '${brand//\'/\\\'}';
\$config['skin_logo'] = '/images/rhinomail.png';
\$config['imap_conn_options'] = ['ssl' => [$tls_options]];
\$config['smtp_conn_options'] = ['ssl' => [$tls_options]];
PHP
  chown 0:33 data/webmail/config/custom.php   # 33 is the web server user inside the container
  chmod 640 data/webmail/config/custom.php

  write_logo
  cat > data/webmail/branding/branding.sh <<'BRAND'
#!/bin/sh
cd /var/www/html/skins/elastic/images
cp /entrypoint-tasks/post-setup/rhinomail.png .
cp /entrypoint-tasks/post-setup/favicon.ico .
cp favicon.ico /var/www/html/public_html/
BRAND
  chmod 755 data/webmail/branding/branding.sh
}

write_files() {
  local f
  for f in compose.yaml mailserver.env; do [ ! -f "$f" ] || cp -p "$f" "$f.bak"; done

  {
    cat <<ENV
POSTMASTER_ADDRESS=postmaster@$domain
SPOOF_PROTECTION=1
ENABLE_FAIL2BAN=1
RSPAMD_LEARN=1
RHINOMAIL_INBOUND=${inbound:+yes}
ENV
    if [ "$tls" = selfsigned ]; then
      printf 'SSL_TYPE=manual\nSSL_CERT_PATH=%s/ssl/cert.pem\nSSL_KEY_PATH=%s/ssl/key.pem\n' "$CONFIG" "$CONFIG"
    else
      echo SSL_TYPE=letsencrypt
    fi
    if [ -n "$relay" ]; then
      printf "DEFAULT_RELAY_HOST=[%s]:%s\nRELAY_USER='%s'\nRELAY_PASSWORD__FILE=%s/relay-password\n" \
        "${relay%:*}" "${relay##*:}" "$relay_user" "$CONFIG"
    fi
  } > mailserver.env

  # Webmail users all share one address, so banning it would lock everybody out (webmail limits sign-in attempts
  # itself).  So never ban this install's own Docker network.  Looked up at each start, because Docker picks it.
  local patches=data/config/user-patches.sh
  if [ ! -f $patches ] || grep -q '^# RhinoMail' $patches; then
    cat > $patches <<'PATCH'
#!/bin/bash
# RhinoMail: written by install.sh. Remove this line to keep your own changes.
while read -r _ net _ _ _ _ _ mask _; do
  [[ $net =~ ^[0-9A-F]{8}$ && $net != 00000000 ]] || continue
  bits=0
  for ((m = 16#$mask; m > 0; m >>= 1)); do bits=$((bits + (m & 1))); done
  nets+=" $((16#${net:6:2})).$((16#${net:4:2})).$((16#${net:2:2})).$((16#${net:0:2}))/$bits"
done < /proc/net/route
printf '[DEFAULT]\nignoreip = 127.0.0.1/8%s\n' "$nets" > /etc/fail2ban/jail.d/docker-network.local

# Mail that arrives through Cloudflare: an extra door on port 2525, not published, that accepts the real sender's
# address from the inbound container, so that spam checks look at the sender and not at the container.
if [ "$RHINOMAIL_INBOUND" = yes ]; then
  nets=${nets# }
  postconf -M '2525/inet=2525 inet n - n - - smtpd'
  postconf -P '2525/inet/syslog_name=postfix/inbound' "2525/inet/smtpd_authorized_xclient_hosts=${nets// /,}"
  # The same without the spam filter, for when the sender's address cannot be read: the filter would take all mail for forged.
  postconf -M '2526/inet=2526 inet n - n - - smtpd'
  postconf -P '2526/inet/syslog_name=postfix/inbound-unfiltered' '2526/inet/smtpd_milters='
fi
PATCH
  fi

  {
    # Ports listen on IPv4 only: without an IPv6 Docker network, IPv6 visitors would all appear to come from
    # Docker's own address, and one attacker could get everybody banned.
    cat <<YAML
services:
  mailserver:
    image: $IMAGE
    container_name: rhinomail
    hostname: $host
    networks:
      default:
        aliases: ["$host"]   # webmail connects by this name, so the certificate matches
    env_file: mailserver.env
    ports:
      - "0.0.0.0:25:25"     # mail from other servers
      - "0.0.0.0:465:465"   # sending from mail apps (SSL/TLS)
      - "0.0.0.0:587:587"   # sending from mail apps (STARTTLS)
      - "0.0.0.0:993:993"   # reading mail (IMAP, SSL/TLS)
    volumes:
      - ./data/mail:/var/mail
      - ./data/state:/var/mail-state
      - ./data/logs:/var/log/mail
      - ./data/config:$CONFIG
      - /etc/localtime:/etc/localtime:ro
YAML
    [ "$tls" = selfsigned ] || echo "      - ./data/certs:/etc/letsencrypt:ro"
    cat <<'YAML'
    cap_add:
      - NET_ADMIN   # lets Fail2ban block attackers
    restart: always
    stop_grace_period: 1m
    healthcheck:
      test: dms-healthcheck
      start_period: 30s
YAML
    if [ -n "$webmail_port" ]; then
      cat <<YAML

  webmail:
    image: $WEBMAIL
    container_name: rhinomail-webmail
    labels:
      rhinomail.branding: "$(cat data/webmail/branding/* | cksum | cut -d' ' -f1)"   # a new logo restarts the container
    environment:
      ROUNDCUBEMAIL_DEFAULT_HOST: ssl://$host
      ROUNDCUBEMAIL_DEFAULT_PORT: 993
      ROUNDCUBEMAIL_SMTP_SERVER: ssl://$host
      ROUNDCUBEMAIL_SMTP_PORT: 465
      ROUNDCUBEMAIL_USERNAME_DOMAIN: $domain
      ROUNDCUBEMAIL_UPLOAD_MAX_FILESIZE: 18M   # attachments grow by a third in transit; the server takes 25 MB
    ports:
      - "$webmail_port:80"
    volumes:
      - ./data/webmail/db:/var/roundcube/db
      - ./data/webmail/config:/var/roundcube/config:ro
      - ./data/webmail/branding:/entrypoint-tasks/post-setup:ro
YAML
      [ "$tls" != selfsigned ] || echo "      - ./data/config/ssl/cert.pem:/etc/mailserver-cert.pem:ro"
      cat <<'YAML'
    restart: always
    healthcheck:
      test: ["CMD", "php", "-r", "exit(@fsockopen('127.0.0.1', 80) ? 0 : 1);"]
      interval: 10s
      start_period: 60s
YAML
    fi
    if [ -n "$inbound" ]; then
      cat <<YAML

  inbound:   # takes mail from the Cloudflare Worker and hands it to the mail server
    image: $PYTHON
    container_name: rhinomail-inbound
    command: ["python", "-u", "/receiver.py"]
    env_file: data/inbound/secret.env
    user: "65534:65534"
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    labels:
      rhinomail.version: "$(cksum < data/inbound/receiver.py | cut -d' ' -f1)"   # a new script restarts the container
    ports:
      - "$inbound_port:8000"
    volumes:
      - ./data/inbound/receiver.py:/receiver.py:ro
    restart: always
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request as u; u.urlopen('http://127.0.0.1:8000/', timeout=3)"]
      interval: 10s
      start_period: 20s
YAML
    fi
    if [ "$tls" != selfsigned ]; then
      cat <<YAML

  certbot:   # renews the certificate; the mail server picks up the new one by itself
    image: $CERTBOT
    entrypoint: ["/bin/sh", "-c", "trap exit TERM; while :; do certbot renew; sleep 12h & wait \$\$!; done"]
    volumes:
      - ./data/certs:/etc/letsencrypt
      - ./data/secrets:/secrets:ro
    restart: always
YAML
      [ "$tls" != http ] || printf '    ports:\n      - "80:80"\n'
    fi
  } > compose.yaml
}

make_certificate() {
  local args=()
  if [ "$tls" = selfsigned ]; then
    [ ! -f data/config/ssl/cert.pem ] || return 0
    say "Creating a self-signed certificate"
    mkdir -p data/config/ssl
    docker run --rm --entrypoint openssl -v "$PWD/data/config/ssl:/ssl" "$IMAGE" \
      req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$host" -addext "subjectAltName=DNS:$host" \
      -keyout /ssl/key.pem -out /ssl/cert.pem 2>/dev/null
    chmod 600 data/config/ssl/key.pem
    return
  fi
  if [ "$tls" = cloudflare ]; then
    [ -z "${CF_API_TOKEN:-}" ] ||
      (umask 077; printf 'dns_cloudflare_api_token = %s\n' "$CF_API_TOKEN" > data/secrets/cloudflare.ini)
    args=(--dns-cloudflare --dns-cloudflare-credentials /secrets/cloudflare.ini --dns-cloudflare-propagation-seconds 30)
  else
    args=(--standalone)
  fi
  [ ! -e "data/certs/live/$host/fullchain.pem" ] || return 0
  say "Requesting a Let's Encrypt certificate for $host"
  [ "$tls" != http ] || args+=(--preferred-challenges http)
  local publish=()
  [ "$tls" != http ] || publish=(-p 80:80)
  docker run --rm "${publish[@]}" -v "$PWD/data/certs:/etc/letsencrypt" -v "$PWD/data/secrets:/secrets:ro" "$CERTBOT" \
    certonly --non-interactive --agree-tos -m "$email" -d "$host" "${args[@]}"
}

# Runs the mail server's own setup tool without needing the server to be running yet.
offline_setup() {
  docker run --rm -v "$PWD/data/config:$CONFIG" "$IMAGE" setup "$@" </dev/null
}

# The two halves of receiving through Cloudflare: a Worker there, and a small receiver here.
write_inbound() {
  local secret
  mkdir -p data/inbound/worker
  chmod 755 data/inbound
  [ -s data/inbound/secret.env ] ||
    (umask 077; echo "INBOUND_SECRET=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" > data/inbound/secret.env)
  secret=$(sed -n 's/^INBOUND_SECRET=//p' data/inbound/secret.env)
  (umask 077; printf '{"SECRET": "%s"}\n' "$secret" > data/inbound/worker/secrets.json)

  cat > data/inbound/receiver.py <<'PYTHON'
"""Takes mail from the RhinoMail Cloudflare Worker over HTTP and hands it to the mail server.

The answer's X-RhinoMail header tells the Worker what happened: delivered, refused (for good) or deferred (try later).
"""
import hmac, ipaddress, os, re, smtplib, socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

SECRET = "Bearer " + os.environ["INBOUND_SECRET"]
MAX_SIZE = 30_000_000
ADDRESS = re.compile(r"[^\s<>\x00-\x1f\x7f]+@[^\s<>@\x00-\x1f\x7f]+")
HOSTNAME = re.compile(r"(?=.{4,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9-]{2,63}")


def real_sender(message):
    """The server that gave this mail to Cloudflare, from the Received line that Cloudflare put on top.

    Only the first Received line counts. The sender can write anything in the ones below it.
    """
    head = re.split(rb"\r?\n\r?\n", message, maxsplit=1)[0].decode("latin-1")
    head = re.sub(r"\r?\n[ \t]+", " ", head)
    line = re.search(r"^Received:(.*)$", head, re.I | re.M)
    found = line and re.match(r"\s*from\s+(\S+)\s+(.*?)\s+by\s+\S*cloudflare\S*\s", line[1], re.I)
    if not found:
        return None
    for part in re.split(r"[\s()\[\]]+", found[2]):
        try:
            ip = ipaddress.ip_address(re.sub("^IPv6:", "", part, flags=re.I))
        except ValueError:
            continue
        if ip.is_global:
            return found[1], ip
    return None


def verified_name(ip):
    try:
        name = socket.gethostbyaddr(str(ip))[0]
        addresses = {ipaddress.ip_address(a[4][0]) for a in socket.getaddrinfo(name, None)}
        if ip in addresses and HOSTNAME.fullmatch(name):
            return name
    except (OSError, ValueError):
        pass
    return "[UNAVAILABLE]"


def deliver(sender, recipient, message):
    message = re.sub(rb"\r\n|\r|\n", b"\r\n", message)
    source = real_sender(message)
    if not source:
        print("WARNING: cannot read the sender's address from Cloudflare's Received line; delivering without the spam filter")
    with smtplib.SMTP("mailserver", 2525 if source else 2526, local_hostname="rhinomail-inbound.internal", timeout=50) as smtp:
        smtp.ehlo()
        if source:
            helo, ip = source
            helo = helo if HOSTNAME.fullmatch(helo) else "unknown.invalid"
            address = f"IPV6:{ip}" if ip.version == 6 else str(ip)
            code, text = smtp.docmd("XCLIENT", f"NAME={verified_name(ip)} ADDR={address}")
            if code != 220:
                return code, text
            smtp.ehlo(helo)
        for step in (lambda: smtp.mail(sender, ["BODY=8BITMIME"]), lambda: smtp.rcpt(recipient)):
            code, text = step()
            if code >= 300:
                return code, text
        return smtp.data(message)


class Handler(BaseHTTPRequestHandler):
    timeout = 100

    def answer(self, status, result, text=""):
        body = text.encode()
        self.send_response(status)
        if result:
            self.send_header("X-RhinoMail", result)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(200, None, "RhinoMail inbound is running\n")

    def do_POST(self):
        self.close_connection = True
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), SECRET.encode()):
            return self.answer(401, None, "wrong secret\n")
        try:
            size = int(self.headers["Content-Length"])
        except (TypeError, ValueError):
            return self.answer(411, None, "length required\n")
        if not 0 < size <= MAX_SIZE:
            return self.answer(413, "refused", "Message too large")
        sender = unquote(self.headers.get("X-Envelope-From", ""))
        recipient = unquote(self.headers.get("X-Envelope-To", ""))
        if (sender and not ADDRESS.fullmatch(sender)) or not ADDRESS.fullmatch(recipient):
            return self.answer(422, "refused", "Invalid address")
        message = self.rfile.read(size)
        if len(message) != size:
            return self.answer(400, None, "incomplete\n")
        try:
            code, text = deliver(sender, recipient, message)
        except (OSError, smtplib.SMTPException, UnicodeError) as error:
            code, text = 451, repr(error).encode()
        text = " ".join(text.decode("utf-8", "replace").split())
        result = "delivered" if code == 250 else "refused" if code >= 500 else "deferred"
        print(f"{result}: from=<{sender}> to=<{recipient}> size={size} {code} {text}")
        self.answer({"delivered": 200, "refused": 422, "deferred": 503}[result], result, text)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8000), Handler).serve_forever()
PYTHON
  chmod 644 data/inbound/receiver.py

  cat > data/inbound/worker/wrangler.json <<JSON
{
  "name": "$worker",
  "main": "worker.js",
  "compatibility_date": "2026-12-01",
  "workers_dev": false,
  "preview_urls": false,
  "observability": { "enabled": true },
  "triggers": { "crons": ["*/5 * * * *"] },
  "vars": { "ENDPOINT": "https://$inbound/", "FORWARD": "$forward" },
  "kv_namespaces": [{ "binding": "HELD" }]
}
JSON
  cat > data/inbound/worker/worker.js <<'WORKER'
// RhinoMail: hands incoming mail to the server at home through its Cloudflare tunnel.
// If the server can't take a message right now, it is kept here and tried again every five minutes for 14 days.
const DAYS_KEPT = 14;

export default {
  async email(message, env) {
    const body = await new Response(message.raw).arrayBuffer();
    const envelope = { from: message.from, to: message.to };
    const { result, reason } = await deliver(env, envelope, body);
    console.log(result, envelope.to, reason);
    if (result === "refused") return message.setReject(reason);
    if (result !== "delivered") await keep(env, "held", envelope, body);
    // The server has the message or will get it later, so a failed copy must not bounce or repeat it.
    for (const target of targets(env, envelope.to)) {
      try {
        await message.forward(target);
        console.log("forwarded", envelope.to, target);
      } catch (error) {
        console.error("not forwarded", envelope.to, target, String(error));
      }
    }
  },

  async scheduled(event, env) {
    const { keys } = await env.HELD.list({ prefix: "held:", limit: 40 });
    for (const { name, metadata } of keys) {
      const body = await env.HELD.get(name, "arrayBuffer");
      if (!body) continue;
      const { result, reason } = await deliver(env, metadata, body);
      console.log("retry", result, metadata.to, reason);
      if (result === "offline") return;
      if (result === "deferred") continue;
      // Too late to tell the sender, so keep a refused message where it can still be looked at.
      if (result === "refused") await keep(env, "refused", metadata, body);
      await env.HELD.delete(name);
    }
  },
};

// FORWARD looks like "address=target address=target"
function targets(env, address) {
  const pairs = (env.FORWARD || "").split(" ").map((pair) => pair.split("="));
  return pairs.filter(([from]) => from === address.toLowerCase()).map(([, target]) => target);
}

function keep(env, kind, envelope, body) {
  return env.HELD.put(`${kind}:${Date.now()}:${crypto.randomUUID()}`, body, {
    expirationTtl: DAYS_KEPT * 86400,
    metadata: envelope,
  });
}

async function deliver(env, envelope, body) {
  try {
    const response = await fetch(env.ENDPOINT, {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(60000),
      headers: {
        authorization: `Bearer ${env.SECRET}`,
        "content-type": "message/rfc822",
        "x-envelope-from": encodeURIComponent(envelope.from),
        "x-envelope-to": encodeURIComponent(envelope.to),
      },
      body,
    });
    // Trust only an answer from RhinoMail itself, not a sign-in or error page in front of it.
    const result = response.headers.get("x-rhinomail");
    const reason = (await response.text()).slice(0, 300);
    if (result) return { result, reason };
    return { result: "offline", reason: `HTTP ${response.status}` };
  } catch (error) {
    return { result: "offline", reason: String(error) };
  }
}
WORKER
}

deploy_worker() {
  say "Installing the Worker on Cloudflare"
  CLOUDFLARE_API_TOKEN=$CF_WORKERS_TOKEN CLOUDFLARE_ACCOUNT_ID=${CF_ACCOUNT_ID:-} \
    docker run --rm -e CLOUDFLARE_API_TOKEN -e CLOUDFLARE_ACCOUNT_ID -e CI=1 -e WRANGLER_SEND_METRICS=false \
    -v "$PWD/data/inbound/worker:/worker" -w /worker "$NODE" \
    npx --yes "$WRANGLER" deploy --secrets-file secrets.json </dev/null ||
    die "Cloudflare did not accept the Worker; the reason is above. The mail server itself is running."
}

new_password() { od -An -N12 -tx1 /dev/urandom | tr -d ' \n'; }

# Creates a mailbox unless it exists, and notes its password for the summary at the end.
add_mailbox() {
  local accounts=data/config/postfix-accounts.cf
  ! grep -qsiF -- "$1|" $accounts || return 0
  say "Creating the mailbox $1"
  offline_setup email add "$1" "$2"
  grep -qsiF -- "$1|" $accounts || die "The mailbox could not be created."
  # Shown here too, in case a later step fails
  echo "Password for $1: $2"
  passwords+="    $1    $2"$'\n'
}

create_mailbox() {
  local user
  add_mailbox "$email" "${MAIL_PASSWORD:-$(new_password)}"
  for user in $users; do add_mailbox "$user" "$(new_password)"; done
  if [ "$email" != "postmaster@$domain" ] &&
     ! grep -qsi "^postmaster@$domain" data/config/postfix-virtual.cf; then
    offline_setup alias add "postmaster@$domain" "$email"
  fi
}

start() {
  say "Starting the mail server (this can take a few minutes)"
  docker compose up -d --remove-orphans "$@" --wait --wait-timeout 300 || {
    docker compose logs --no-color --tail 40 || true
    die "The mail server did not start. The log above shows why."
  }
}

write_dns_records() {
  local dkim="data/config/rspamd/dkim/$domain-mail.public.dns.txt" spf="v=spf1 mx ~all"
  if [ ! -s "$dkim" ]; then
    say "Creating the DKIM signing key"
    docker compose exec -T mailserver setup config dkim domain "$domain" </dev/null >/dev/null
    [ -s "$dkim" ] || die "The DKIM key could not be created."
    # Start again with the key in place. Otherwise the server reloads itself a moment later, delaying the first mail.
    start --force-recreate
  fi
  [ -z "$relay" ] || spf="v=spf1 mx include:YOUR-RELAY-SERVICE ~all      (the relay service tells you what to include)"
  if [ -n "$inbound" ]; then
    spf="v=spf1 include:_spf.mx.cloudflare.net ~all"
    [ -z "$relay" ] || spf="v=spf1 include:_spf.mx.cloudflare.net include:YOUR-RELAY-SERVICE ~all      (the relay service tells you what to include)"
    cat > dns-records.txt <<DNS
Cloudflare adds the MX records itself when you turn on Email Routing. Do not add an A or MX record for $host.
Check that these exist, and add the ones that are missing:

Type  Name                        Value
TXT   $domain    $spf
TXT   _dmarc.$domain    v=DMARC1; p=none; rua=mailto:postmaster@$domain
TXT   mail._domainkey.$domain    $(cat "$dkim")

Keep only one SPF record (v=spf1) per domain. If one exists, merge the two.
Turning on Email Routing moves ALL mail for $domain to this server.
DNS
    return
  fi
  cat > dns-records.txt <<DNS
Add these at your DNS provider. On Cloudflare set the A record to "DNS only" (grey cloud).

Type  Name                        Value
A     $host    YOUR-PUBLIC-IP
MX    $domain    $host    (priority 10)
TXT   $domain    $spf
TXT   _dmarc.$domain    v=DMARC1; p=none; rua=mailto:postmaster@$domain
TXT   mail._domainkey.$domain    $(cat "$dkim")

Keep only one SPF record (v=spf1) per domain. If one exists, merge the two.
Changing the MX record moves ALL mail for $domain to this server.

Reverse DNS (PTR): ask your internet or hosting provider to point YOUR-PUBLIC-IP to $host
DNS
}

main() {
  local dir host email domain tls relay relay_user webmail_port inbound inbound_port worker forward pair brand logo users user passwords="" label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
  umask 022
  check_docker
  dir=$HOME/docker/rhinomail
  [ ! -f "$HOME/docker/email-server/settings" ] || dir=$HOME/docker/email-server   # the folder before the RhinoMail name
  dir=$(realpath -m "${MAIL_DIR:-$dir}")

  # --- Settings: this run's, else the remembered ones, else the defaults ------
  host=${MAIL_HOST:-$(saved host)}
  host=${host:-mail.rhinopctec.pro}
  host=${host,,}
  [[ $host =~ ^$label(\.$label){2,}$ ]] || die "MAIL_HOST '$host' is not a full server name such as mail.example.com."
  email=${MAIL_ADMIN:-$(saved email)}
  email=${email:-admin@${host#*.}}
  email=${email,,}
  [[ $email =~ ^[a-z0-9._-]+@$label(\.$label)+$ ]] || die "MAIL_ADMIN '$email' is not a valid email address."
  domain=${email#*@}
  # Only added when asked for or on the first run, so that a mailbox you delete later stays deleted
  users=${MAIL_USERS:-}
  if [ -z "$users" ] && [ -z "$(saved users_added)" ] && [ "$domain" = rhinopctec.pro ]; then
    users="support@$domain ralph@$domain"
  fi
  users=${users,,}
  for user in $users; do
    [[ $user =~ ^[a-z0-9._-]+@$label(\.$label)+$ ]] || die "MAIL_USERS: '$user' is not a valid email address."
  done
  tls=${MAIL_TLS:-${CF_API_TOKEN:+cloudflare}}
  tls=${tls:-$(saved tls)}
  tls=${tls:-selfsigned}
  case $tls in
    selfsigned|http) ;;
    cloudflare) [ -n "${CF_API_TOKEN:-}" ] || [ -s "$dir/data/secrets/cloudflare.ini" ] || die "Set CF_API_TOKEN too." ;;
    *) die "MAIL_TLS must be selfsigned, cloudflare or http." ;;
  esac
  relay=${MAIL_RELAY:-$(saved relay)}
  [ "$relay" != none ] || relay=""
  relay_user=${RELAY_USER:-$(saved relay_user)}
  if [ -n "$relay" ]; then
    [[ $relay =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]] || die "MAIL_RELAY must look like smtp.example.com:587."
    [ "${relay##*:}" != 465 ] || die "Use the relay service's STARTTLS port, usually 587, instead of 465."
    [ -n "$relay_user" ] || die "Set RELAY_USER too."
    [[ $relay_user != *"'"* ]] || die "RELAY_USER cannot contain a single quote."
    [ -n "${RELAY_PASSWORD:-}" ] || [ -s "$dir/data/config/relay-password" ] || die "Set RELAY_PASSWORD too."
  fi
  webmail_port=${WEBMAIL_PORT:-$(saved webmail_port)}
  webmail_port=${webmail_port:-8895}
  [ "$webmail_port" = none ] || { [[ $webmail_port =~ ^[1-9][0-9]{0,4}$ ]] && [ "$webmail_port" -le 65535 ]; } ||
    die "WEBMAIL_PORT must be a number from 1 to 65535, or none."
  local remember_port=$webmail_port
  [ "$webmail_port" != none ] || webmail_port=""
  inbound=${MAIL_INBOUND:-$(saved inbound)}
  inbound=${inbound,,}
  [ "$inbound" != none ] || inbound=""
  [ -z "$inbound" ] || [[ $inbound =~ ^$label(\.$label){2,}$ ]] ||
    die "MAIL_INBOUND must be a tunnel hostname such as rhinomail-inbound.$domain, without https://."
  inbound_port=${INBOUND_PORT:-$(saved inbound_port)}
  inbound_port=${inbound_port:-8896}
  [[ $inbound_port =~ ^[1-9][0-9]{0,4}$ ]] && [ "$inbound_port" -le 65535 ] || die "INBOUND_PORT must be a number from 1 to 65535."
  # Two servers can share one Cloudflare account, so the Worker is named after the domain. Installs from before that
  # keep the old name; a new one would leave their catch-all rule pointing to the old Worker.
  worker=$(saved worker)
  if [ -z "$worker" ]; then
    worker=rhinomail-inbound
    if [ "$domain" != rhinopctec.pro ] && [ -z "$(saved inbound)" ]; then
      worker=rhinomail-inbound-${domain//./-}
      worker=${worker:0:63}
      worker=${worker%-}
    fi
  fi
  forward=${MAIL_FORWARD:-$(saved forward)}
  forward=${forward,,}
  forward=${forward//[[:space:]]/ }
  [ "$forward" != none ] || forward=""
  for pair in $forward; do
    [[ $pair =~ ^[a-z0-9._-]+@$label(\.$label)+=[a-z0-9._+-]+@$label(\.$label)+$ ]] ||
      die "MAIL_FORWARD: '$pair' must look like info@$domain=someone@gmail.com."
    [[ ${pair%%=*} = *@"$domain" && $pair != *@"$domain" ]] ||
      die "MAIL_FORWARD: '$pair' must go from an address at $domain to one somewhere else."
  done
  [ -z "$forward" ] || [ -n "$inbound" ] || die "MAIL_FORWARD works only together with MAIL_INBOUND."
  brand=${MAIL_BRAND:-$(saved brand)}
  brand=${brand:-RhinoMail}
  [[ ${#brand} -le 60 && $brand != *[[:cntrl:]\\\<\>]* ]] || die "MAIL_BRAND can have up to 60 characters, without < > or \\."
  logo=${MAIL_LOGO:-}
  case $logo in ''|none|https://*) ;; *) logo=$(realpath -m -- "$logo") ;; esac
  [ -z "${CF_WORKERS_TOKEN:-}" ] || [ -n "$inbound" ] || die "Set MAIL_INBOUND too."

  # --- Install or update ------------------------------------------------------
  check_existing
  check_ports
  mkdir -p "$dir"
  cd "$dir"
  mkdir -p data/{mail,state,logs,config,certs,secrets}
  chmod 700 data/secrets
  [ -z "${RELAY_PASSWORD:-}" ] || (umask 077; printf '%s' "$RELAY_PASSWORD" > data/config/relay-password)
  [ -z "$inbound" ] || write_inbound
  [ -z "$logo" ] || save_logo
  [ -z "$webmail_port" ] || write_webmail_config
  write_files
  say "Downloading"
  docker compose pull
  make_certificate
  create_mailbox
  start
  write_dns_records
  printf '%s\n' "host=$host" "email=$email" "tls=$tls" "relay=$relay" "relay_user=$relay_user" \
    "webmail_port=$remember_port" "users_added=yes" "inbound=$inbound" "inbound_port=$inbound_port" "worker=$worker" \
    "brand=$brand" "forward=$forward" > settings
  [ -z "${CF_WORKERS_TOKEN:-}" ] || deploy_worker

  say "$brand is running"
  cat <<DONE

  Folder            $dir
  Incoming (IMAP)   $host  port 993  SSL/TLS
  Outgoing (SMTP)   $host  port 465  SSL/TLS
DONE
  if [ -n "$webmail_port" ]; then
    echo "  Webmail           http://$(hostname -I 2>/dev/null | awk '{print $1}'):$webmail_port   (not encrypted: office network only, see README)"
  fi
  if [ -n "$passwords" ]; then
    printf '\n  New mailboxes and their passwords:\n%s\n  Save the passwords now; they are not stored in readable form.\n' "$passwords"
  else
    printf '\n  Mailboxes and passwords are unchanged.\n'
  fi
  printf '\nTo exchange mail with the internet, finish these DNS records (saved in %s/dns-records.txt):\n\n' "$dir"
  cat dns-records.txt
  if [ -n "$inbound" ]; then
    cat <<NEXT

Receiving through Cloudflare, if not done yet:
  1. Tunnel: add the public hostname $inbound, type HTTP, URL <this server's address>:$inbound_port. No Access application on it.
  2. Worker: $([ -n "${CF_WORKERS_TOKEN:-}" ] && echo "installed just now." || echo "run this installer again with CF_WORKERS_TOKEN set.")
  3. Cloudflare dashboard: Email Routing, turn it on for $domain, then set the catch-all rule to "Send to a Worker": $worker.
NEXT
    if [ -n "$forward" ]; then
      printf '\nCopies of incoming mail (each target must be confirmed under Email Routing, Destination addresses):\n'
      for pair in $forward; do echo "  ${pair%%=*} -> ${pair#*=}"; done
      [ -n "${CF_WORKERS_TOKEN:-}" ] || echo "  A change here only works after you run this installer again with CF_WORKERS_TOKEN set."
    fi
  fi
}

# Everything is in main() so a partly downloaded script does nothing
main "$@"
