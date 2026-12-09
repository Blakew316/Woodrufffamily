// The alert rules (Packages/AlertRules: which Mac sends the alerts, what's decided about a camera event, the Mac's
// picture message to the TVs) are a package of their own so GitHub's quick check can test them on Linux before a
// release ships. Everything that imports WoodruffKit has them too.
@_exported import AlertRules
