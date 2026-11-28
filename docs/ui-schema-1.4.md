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
