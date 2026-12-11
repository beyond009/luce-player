#!/bin/zsh
# Test Jellyfin and Emby servers (native macOS builds, run from /tmp/mediaservers, not installed),
# listening on this Mac only (127.0.0.1):
#   Jellyfin http://127.0.0.1:18096   Emby http://127.0.0.1:18097   user: test  password: test
# Media: testsuite/library (Movies and TV as two libraries).
# Usage: scripts/media_servers.sh fetch | up | down | clean
#   fetch: download the servers (through $PROXY if set) into /tmp/mediaservers
#   clean: down + delete server data (keeps downloads)
set -u
cd "${0:A:h}/.."
LIB="$PWD/testsuite/library"
D=/tmp/mediaservers
PROXY=${PROXY:-${HTTPS_PROXY:-}}   # optional proxy
JF_URL=https://repo.jellyfin.org/files/server/macos/stable/v12.4/arm64/jellyfin_12.4-arm64.dmg
EMBY_URL=https://github.com/MediaBrowser/Emby.Releases/releases/download/4.10.3.0/embyserver-osx-arm64-4.10.3.0.zip
H='Content-Type: application/json'
AUTH='MediaBrowser Client="setup", Device="script", DeviceId="setup-script", Version="1"'

wait_up() {   # $1 = base url
  for i in $(seq 1 90); do curl -sf "$1/System/Info/Public" >/dev/null && return 0; sleep 2; done
  echo "server $1 did not come up"; return 1
}

setup() {     # $1 = base url, $2 = name
  local B=$1
  wait_up $B || return 1
  if ! curl -sf "$B/System/Info/Public" | grep -q '"StartupWizardCompleted":true'; then
  # first-run wizard (both servers have the same Startup API); the default user appears a moment after startup
  for i in $(seq 1 30); do curl -sf -H "Authorization: $AUTH" "$B/Startup/User" | grep -q '"Name"' && break; sleep 1; done
  curl -sf -X POST -H "$H" -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Startup/Configuration" \
       -d '{"UICulture":"zh-CN","MetadataCountryCode":"CN","PreferredMetadataLanguage":"zh"}' >/dev/null
  curl -sf -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Startup/User" >/dev/null
  curl -sf -X POST -H "$H" -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Startup/User" -d '{"Name":"test","Password":"test"}' >/dev/null
  curl -sf -X POST -H "$H" -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Startup/RemoteAccess" -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null
  curl -sf -X POST -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Startup/Complete" >/dev/null
  sleep 2
  fi
  local TOKEN=$(curl -sf -X POST -H "$H" -H "X-Emby-Authorization: $AUTH" -H "Authorization: $AUTH" "$B/Users/AuthenticateByName" -d '{"Username":"test","Pw":"test"}' \
                | python3 -c 'import json,sys; print(json.load(sys.stdin)["AccessToken"])')
  [[ -z $TOKEN ]] && { echo "$2: login failed"; return 1; }
  # the test clips are under 5 minutes, which servers treat as "no resume point": allow resume from 1 second
  curl -sf -H "X-Emby-Token: $TOKEN" -H "Authorization: $AUTH, Token=\"$TOKEN\"" "$B/System/Configuration" |
    python3 -c 'import json,sys; c=json.load(sys.stdin); c["MinResumeDurationSeconds"]=1; c["MinResumePct"]=1; print(json.dumps(c))' |
    curl -sf -X POST -H "$H" -H "X-Emby-Token: $TOKEN" -H "Authorization: $AUTH, Token=\"$TOKEN\"" "$B/System/Configuration" -d @- >/dev/null \
    || echo "$2: could not change resume settings"
  if curl -sf -H "X-Emby-Token: $TOKEN" -H "Authorization: $AUTH, Token=\"$TOKEN\"" "$B/Library/VirtualFolders" | grep -q '"Name"'; then
    echo "$2 ready: $B (test/test)"; return 0
  fi
  for spec in "Movies:movies:$LIB/Movies" "TV:tvshows:$LIB/TV"; do
    local name=${spec%%:*} rest=${spec#*:}; local type=${rest%%:*} dir=${rest#*:}
    local qpath=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$dir")
    curl -sf -X POST -H "$H" -H "X-Emby-Token: $TOKEN" -H "Authorization: $AUTH, Token=\"$TOKEN\"" \
         "$B/Library/VirtualFolders?name=$name&collectionType=$type&paths=$qpath&refreshLibrary=true" \
         -d "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"$dir\"}]}}" >/dev/null || echo "$2: add library $name failed"
  done
  echo "$2 ready: $B (test/test)"
}

case ${1:-up} in
  fetch)
    mkdir -p $D/dl && cd $D/dl
    [[ -f jellyfin.dmg ]] || curl -sSL ${PROXY:+-x} ${PROXY:+$PROXY} -o jellyfin.dmg $JF_URL
    [[ -f emby.zip ]] || curl -sSL ${PROXY:+-x} ${PROXY:+$PROXY} -o emby.zip $EMBY_URL
    cd $D && rm -rf emby jf && mkdir emby jf && ditto -x -k dl/emby.zip emby
    M=$(hdiutil attach -nobrowse -readonly dl/jellyfin.dmg | tail -1 | awk -F'\t' '{print $NF}')
    ditto "$M/Jellyfin.app" jf/Jellyfin.app && hdiutil detach "$M" -quiet
    ;;
  up)
    [[ -d $D/jf/Jellyfin.app && -d $D/emby/osx-arm64 ]] || { echo "run: $0 fetch"; exit 1; }
    mkdir -p $D/jfdata/{data,config,cache,log} $D/embydata/config
    # listen on localhost only, on our own ports (configs written before first start)
    [[ -f $D/jfdata/config/network.xml ]] || cat > $D/jfdata/config/network.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<NetworkConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
  <InternalHttpPort>18096</InternalHttpPort>
  <InternalHttpsPort>18920</InternalHttpsPort>
  <LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>
  <EnableIPv6>false</EnableIPv6>
  <AutoDiscovery>false</AutoDiscovery>
  <EnableUPnP>false</EnableUPnP>
</NetworkConfiguration>
EOF
    [[ -f $D/embydata/config/system.xml ]] || cat > $D/embydata/config/system.xml <<'EOF'
<?xml version="1.0"?>
<ServerConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
  <HttpServerPortNumber>18097</HttpServerPortNumber>
  <PublicPort>18097</PublicPort>
  <HttpsPortNumber>18921</HttpsPortNumber>
  <PublicHttpsPort>18921</PublicHttpsPort>
  <LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>
  <EnableUPnP>false</EnableUPnP>
</ServerConfiguration>
EOF
    JB="$D/jf/Jellyfin.app/Contents/MacOS"
    pgrep -f "$JB/jellyfin" >/dev/null || nohup "$JB/jellyfin" --datadir $D/jfdata/data --configdir $D/jfdata/config \
        --cachedir $D/jfdata/cache --logdir $D/jfdata/log --webdir "$D/jf/Jellyfin.app/Contents/Resources/jellyfin-web" \
        --ffmpeg "$JB/ffmpeg" > $D/jellyfin.out 2>&1 &
    EB="$D/emby/osx-arm64/EmbyServer.app/Contents/MacOS"
    pgrep -f "$EB/EmbyServer" >/dev/null || nohup "$EB/EmbyServer" -programdata $D/embydata > $D/emby.out 2>&1 &
    setup http://127.0.0.1:18096 Jellyfin
    setup http://127.0.0.1:18097 Emby
    echo "listening:"; lsof -nP -iTCP -sTCP:LISTEN | grep -E "jellyfin|EmbyServ" | awk '{print $1, $9}' | sort -u
    ;;
  down)
    pkill -f "$D/jf/Jellyfin.app/Contents/MacOS/jellyfin"; pkill -f "$D/emby/osx-arm64/EmbyServer.app"; true
    ;;
  clean)
    $0 down; sleep 2; rm -rf $D/jfdata $D/embydata $D/*.out
    ;;
esac
