# Hide an extra Spotlight entry for a wrapped iOS app

On macOS 27, Spotlight can index both an installed app in Applications and
the iOS app in its Wrapper folder. If search shows both, run the following
from the desktop session without sudo. Replace the example bundle ID.

```sh
bash tools/tb710fu_app_icons.sh prepare com.example.app
```

The script looks for a single matching wrapper and opens Finder and
Spotlight settings. Drag **only the selected Wrapper folder** into Search
Privacy and click Done. Leave the outer app indexed. To undo this, remove
the folder from Search Privacy.

After indexing finishes, search again. If the Apps panel is stale, close it
and finish using Siri first. The optional refresh asks the inactive Siri AI
service to quit normally, restarts it, and opens Apps.

```sh
bash tools/tb710fu_app_icons.sh refresh com.example.app
```

Use Show in Finder to check that the remaining search result points to the
outer application. This workaround only affects discoverability. It does
not guarantee that the unfiltered grid will show the app or fix launch
errors such as POSIX 153.
