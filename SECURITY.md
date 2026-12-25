# Security

Use LumaLink on a trusted private network. Keep pairing codes private and avoid port forwarding. Anyone with the code can connect to the receiver. Disconnect and rotate the code to revoke saved pairings.

The connection uses TLS 1.2 with a pre-shared key. This mode lacks forward secrecy. Bonjour advertises device and screen names and a receiver identifier. Keychain stores the receiver code and explicitly remembered pairings.

Audio and remote input require consent on both Macs. Remote input can affect the focused app on the sender. Use it only with a trusted peer.

## Report a vulnerability

[Report privately on GitHub](https://github.com/uknijay/LumaLink/security/advisories/new). Include the app version, macOS version and reproduction steps. Omit pairing codes, keys, personal data and captured media.
