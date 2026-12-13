## Created with Capacitor Create App

This app was created using [`@capacitor/create-app`](https://github.com/ionic-team/create-capacitor-app),
and comes with a very minimal shell for building an app.

### Running this example

To run the provided example, you can use `npm start` command.

```bash
npm start
```

### Native platforms

`npx cap add ios` / `npx cap sync` work as in any app. One thing to know: the plugin is linked
from the repository root (`file:..`), and Capacitor CLI 9 rewrites the `Package.swift` of every
plugin it syncs so that it points at the app's own Capacitor package. Here that is the
repository's `Package.swift`. Do not commit that change:

```bash
git checkout -- ../Package.swift
```
