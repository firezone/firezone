# `/device/v1` wire fixtures

Example messages for the parts of the `/device/v1` protocol that carry the preshared key, in
both modes:

- `device_v1`: each device gets its peer's `psk_public_key` and derives the preshared key and
  ICE credentials itself.
- `portal`: the portal sends the `preshared_key` and ICE credentials. A message with no
  `psk_mode` is in this mode.

Each file is `{"event": ..., "payload": ...}`. Names are `<event>.<case>.json`. The `_pool` cases
have a device pool as the target; the others a resource.

| File                                          | Direction        |
| --------------------------------------------- | ---------------- |
| `request_access.json`                         | device to portal |
| `authorize_peer.{device_v1,portal}.json`      | portal to device |
| `authorize_peer.{device_v1,portal}_pool.json` | portal to device |
| `peer_authorized.device_v1.json`              | device to portal |
| `peer_authorized.device_v1_rejected.json`     | device to portal |
| `peer_authorized.portal.json`                 | device to portal |
| `access_granted.{device_v1,portal}.json`      | portal to device |
| `access_granted.{device_v1,portal}_pool.json` | portal to device |
| `access_denied.psk_rejected.json`             | portal to device |

A device rejects its peer's key by sending `peer_authorized` without `psk_public_key`. The
initiator then gets `access_denied` with reason `psk_rejected`. In portal mode the same message
confirms the authorization. A device advertises that it can use `device_v1` with the
`device_psk=1` connect parameter.

`expires_at` in `authorize_peer` is `null` for an authorization that does not expire.

`PortalAPI.Device.ChannelTest` checks that the messages the portal sends have the same fields
and value types as these files, and that the portal accepts the ones a device sends. A Rust
parser for `/device/v1` should load the same files in its tests, for example with
`include_str!`, the way `managed-certificate-claims` loads `../trust_anchors/`.
