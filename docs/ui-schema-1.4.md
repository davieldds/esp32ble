# ESP32BLE UI schema 1.4

Schema 1.4 adds conditional retrieval of the UI descriptor. It uses the [1.3 UI contract](ui-schema-1.3.md) and the [existing BLE framing and service](ui-schema-1.2.md). Existing 1.2 and 1.3 devices keep returning the full descriptor.

See the [1.4 descriptor and reply JSON Schema](ui-schema-1.4.schema.json) and [full descriptor example](ui-schema-1.4.example.json).

## Descriptor revision

A 1.4 device sets `schema_major: 1` and `schema_minor: 4`. Every full describe result, including a single-page result, includes a `revision`. Use the first 16 bytes of a SHA-256 digest encoded as unpadded base64url for a 22-character revision token.

Compute the digest over a deterministic serialization of the **complete** UI descriptor before pagination. Include the protocol and schema versions, device type, device name, ordered tabs, and all descriptor fields. Exclude the revision itself, cursors, and live snapshots. The revision must stay the same across reboots and pagination changes when the descriptor is identical. Recompute it when descriptor content changes, including device name, constraints, or available controls. Precompute it where practical so a match avoids building or serializing the descriptor. The app compares the token as an opaque string.

Current settings values, live readings, map objects, chart samples, and visible/enabled flags continue to use their existing requests and event channels. Include a setting's effect in the revision only if it changes the descriptor.

## Conditional describe

On a cold load, the app sends the usual request, omitting `params`:

```json
{"v":1,"id":51,"method":"device.describe"}
```

On a repeat connection, the app can send the revision of its validated local copy:

```json
{"v":1,"id":52,"method":"device.describe","params":{"if_revision":"coFQkEP_kM8YL5qovlmzbA"}}
```

If it matches the current revision, reply with only the result below. Echo the current revision so the app can confirm its local copy.

```json
{"v":1,"id":52,"result":{"unchanged":true,"revision":"coFQkEP_kM8YL5qovlmzbA"}}
```

If the token is absent, invalid, or different, return the full describe result in the same reply. Include `next_cursor` if the result spans multiple pages. Keep the same revision on every `ui.describe_page` reply. If the requested snapshot is no longer available, return `revision_expired`. The app will retry the full descriptor once in that session.

The app caches only complete, validated 1.4 descriptors, scoped to the iOS identifier of the selected BLE device. It only uses a cached descriptor after the connected device confirms that exact revision. A missing, unreadable, or invalid cache triggers a full load. If a conditional reply fails to confirm the cached revision, the app requests the full descriptor once. A 1.4 full descriptor with a missing or invalid token can still load, with caching disabled for that reply.

## Live setup and failure handling

On both cache hits and full loads, the app subscribes to device events and reads current settings and control state before enabling controls. Existing owner-only BLE authorization applies unchanged.

ESP32BLE 1.4 allows up to 15 seconds for each connection, discovery, or subscription callback. During a request, write acknowledgements and reply fragments renew the 12-second inactivity timer, with a 45-second cap for a single request and a 120-second cap for all connection setup. The app reports the stage and failing request when setup stalls. The `BLESetup` log category records setup stages, descriptor cache hits, and the number of descriptor pages transferred.

## Firmware verification

1. Connect without a cache and verify that the full descriptor loads.
2. Reconnect with the same revision. Verify that only the short describe response is sent and the app reads fresh state.
3. Change a UI field and reconnect. Verify that the new revision triggers a full transfer, including continuation pages.
4. Exercise a restart and a device downgrade or legacy connection. Verify that identical 1.4 firmware returns the same token and earlier firmware still loads its full descriptor.

## Optional on-demand A-GPS download

Firmware can ask ESP32BLE to fetch a URL and pass the response bytes back over the existing owner-only BLE connection. The iPhone makes the HTTPS request. This extension adds no descriptor field, settings control, or endpoint preference. A firmware-defined action, timer, or other trigger can emit the request.

Deploy an ESP32BLE build with this extension before enabling the firmware trigger. Older 1.4 app builds can disconnect when they receive the new event type.

### Tracker firmware implementation

1. Once the app has opened the device screen and completed session setup, allocate the next event sequence and send an event on the existing event characteristic. To support a user-triggered download, put a normal action in the descriptor and emit this event after accepting that action. When using a timer, wait until after the app has read `ui.state` and allow for setup to complete.
2. Record the sequence as a pending transfer, scoped to the physical connection. Keep at most one pending transfer per connection. Set an inactivity timeout (60 seconds suggested), renew it as chunks arrive, and clear partial data on disconnect or timeout. If a download needs to be retried, emit a new event with a fresh sequence. The app processes requests received while the device session is ready, and drops requests received during setup or while a previous download is still in progress.
3. Implement `agps.chunk` and `agps.error` on the existing RPC characteristic. Use the normal RPC envelope and request IDs. The `sequence` in params is the originating event sequence, independent of the RPC ID. Include the event in the same monotonically increasing sequence as UI state and message events. The request is transient and must not appear in `ui.state`.
4. For each chunk, validate the pending sequence, strict Base64, byte offset, and total before accepting it. The total must be stable and within the firmware buffer limit as well as the protocol limit. Stage chunks contiguously starting at offset zero. Reply promptly with `result: {}` after accepting a chunk so the app can send the next one. Any RPC error stops the transfer. On the final chunk, validate the complete payload before queueing it for UART. Use the existing overlay event for asynchronous success or failure feedback if desired.
5. For the NEO-6M, the current service returns concatenated legacy `UBX-AID-EPH` frames. Validate sync, class/ID, length, checksum, and PRN before forwarding. Each frame is 112 bytes. A 32-satellite response is 3,584 bytes, or about 3.7 seconds over 9600 baud 8N1. Keep the BLE handler responsive while writing GPS serial data. If supplying `UBX-AID-INI`, prepare it separately using fresh time and approximate position, then send it with the ephemerides. Receiver acceptance of synthesized HOW and the time-to-first-fix improvement still need a hardware test.

The event has this shape. Replace the example with the raw binary HTTPS endpoint configured by the firmware.

```json
{"v":1,"sequence":42,"type":"agps_request","url":"https://example.com/agps.ubx"}
```

The app makes one GET and accepts HTTP 200 with 1–65,536 response bytes. It follows HTTPS redirects and requires normal iOS certificate trust. It uses no persistent HTTP cache, cookies, or stored credentials. The HTTP request has a 15-second inactivity timeout and a 30-second resource timeout. The app relays the body as opaque bytes.

```json
{"v":1,"id":57,"method":"agps.chunk","params":{"sequence":42,"offset":0,"total":2,"data":"AQI="}}
{"v":1,"id":57,"result":{}}
```

`offset` and `total` are byte counts before Base64 encoding. Chunks contain 1,024 raw bytes except for the possibly shorter final chunk. Completion is signaled when `offset + decoded length == total`. Every chunk fits inside the existing 4,096-byte JSON body limit.

On a download failure the app sends this RPC and expects an empty result. Discard the pending transfer and report or retry as appropriate.

```json
{"v":1,"id":57,"method":"agps.error","params":{"sequence":42,"code":"http"}}
{"v":1,"id":57,"result":{}}
```

Codes are `invalid_url` for a malformed or disallowed source URL, `http` for an unsuccessful HTTP response, `size` for an empty or oversized body, and `network` for a transport failure, including timeout. If the link drops or a chunk RPC fails, firmware should rely on disconnect cleanup or its transfer timeout. There is no automatic replay across reconnects.

## Optional one-shot phone location

A connected device can request one iPhone location fix for GPS startup aiding. This request is independent of the HTTPS download, uses no URL, and can be used on its own. Emit it only when the receiver needs startup assistance.

```json
{"v":1,"sequence":43,"type":"agps_location_request"}
```

Allocate the sequence from the existing event stream. Send the event once the device screen is ready and ESP32BLE is active. The app uses iOS When In Use location permission and asks for it when needed. It requests a single fix with about 100 m desired accuracy, accepts a valid fix timestamped within 15 seconds of receipt, and allows one acquisition per 60 seconds across devices. The acquisition times out after 25 seconds, including any permission prompt. Leaving the device session or backgrounding the app cancels the acquisition. There is no location subscription.

On success, the app sends this RPC. Match `sequence` to the outstanding location request and acknowledge with `result: {}`.

```json
{"v":1,"id":58,"method":"agps.location","params":{"sequence":43,"latitude":48.20,"longitude":16.37,"horizontal_accuracy_m":85.0,"timestamp_ms":1795874400000}}
{"v":1,"id":58,"result":{}}
```

Coordinates are WGS 84 decimal degrees. Accuracy is the estimated horizontal uncertainty in meters and can be coarse, including when the user grants approximate location. The timestamp is the location sample time in Unix epoch milliseconds, UTC. Check age and accuracy before using it as an approximate receiver position for `UBX-AID-INI`. The sample timestamp is for freshness and is distinct from the current GPS time and time uncertainty needed for receiver time aiding. Tracker position reports should continue to use the tracker's own receiver.

On failure, the app sends `agps.location_error` and expects the same empty result. Handle `inactive`, `rate_limited`, `timeout`, `permission_denied`, and `unavailable`.

```json
{"v":1,"id":58,"method":"agps.location_error","params":{"sequence":43,"code":"permission_denied"}}
{"v":1,"id":58,"result":{}}
```

Keep the pending location sequence separate from any ephemeris download. Expire it after 60 seconds or on disconnect and continue ordinary GPS acquisition if the request fails or receives no reply. Enable the trigger after installing an app build that supports this event. Older app builds can disconnect when they receive it.

## Runtime toggle

Declare a boolean switch with `kind: "live"` and `type: "toggle"`. Its state comes from `status.get`. A missing, null, or non-boolean value makes the switch unavailable. An optional `refresh_interval_ms` keeps the switch synchronized while its section is open.

```json
{"id":"sending_paused","kind":"live","type":"toggle","label":"Pause sending packets","refresh_interval_ms":3000}
{"v":1,"id":60,"result":{"values":{"sending_paused":false}}}
{"v":1,"id":61,"method":"control.set","params":{"control":"sending_paused","value":true}}
{"v":1,"id":61,"result":{"value":true}}
```

A tap sends `control.set` immediately with a JSON boolean. The switch displays the last confirmed state until the tracker returns its authoritative boolean. A rejected request leaves that state in place and shows the device error. The toggle creates no settings draft, sends no `config.patch`, and requires no Save. Existing live sliders continue to send numeric values on release.

For packet pause, store the flag in RAM, check it on the packet-sending path, and preserve it across BLE disconnects. Initialize it to false at reboot. Validate owner authorization, visibility/enabled state, control ID, and the boolean type before applying the value. Treat repeated writes to the same value as idempotent and return the actual state. Remove the old saved pause control from the descriptor and change the descriptor revision.

A runtime toggle requires a 1.4 descriptor and ESP32BLE build 15 or later. Older builds can reject a descriptor containing this control. Use `ui_state` for switch availability and `status.get` for its value.
