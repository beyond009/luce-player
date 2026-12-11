#!/bin/zsh
# Print the test user's watch state (position / played) for items matching a name on both test servers.
# Usage: scripts/server_userdata.sh "Lake"
A='MediaBrowser Client="setup", Device="script", DeviceId="setup-script", Version="1"'
for B in http://127.0.0.1:18096 http://127.0.0.1:18097; do
  R=$(curl -s -X POST -H 'Content-Type: application/json' -H "Authorization: $A" -H "X-Emby-Authorization: $A" \
      $B/Users/AuthenticateByName -d '{"Username":"test","Pw":"test"}')
  T=$(echo $R | python3 -c 'import json,sys; print(json.load(sys.stdin)["AccessToken"])')
  U=$(echo $R | python3 -c 'import json,sys; print(json.load(sys.stdin)["User"]["Id"])')
  curl -s -G -H "Authorization: $A, Token=\"$T\"" -H "X-Emby-Token: $T" "$B/Users/$U/Items" \
       --data-urlencode "SearchTerm=$1" -d Recursive=true -d IncludeItemTypes=Movie,Episode |
    python3 -c "
import json,sys
for i in json.load(sys.stdin)['Items']:
    u=i.get('UserData',{}); print('$B', i['Name'], 'pos=%.1fs'%(u.get('PlaybackPositionTicks',0)/1e7), 'played=',u.get('Played'), 'last=',u.get('LastPlayedDate'))"
done
