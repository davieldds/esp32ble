# ESP32BLE protocol and UI schema 1.4

This is the complete firmware reference for ESP32BLE 1.4. The BLE API version is **1.1**, the JSON envelope version is **1**, and the UI descriptor version is **1.4**. The current ESP32BLE client also opens devices using UI schemas 1.2 and 1.3. Earlier 1.4 app builds have different feature coverage. Use build 15 or later for runtime toggles and both GPS startup assistance events.

Use the [descriptor JSON Schema](ui-schema-1.4.schema.json) to validate describe results and pages, and the [example descriptor](ui-schema-1.4.example.json) as a starting point. The schema validates individual messages. The app also checks cross-page consistency, ID uniqueness, range constraints, and data returned by the other RPCs described below.

## RPC and event index

All methods in this table are app-to-device requests. Device-initiated events use the separate event characteristic.

| Method | Purpose |
|---|---|
| `device.describe`, `ui.describe_page` | Load or confirm the firmware-defined UI |
| `ui.state`, `ui.state_page` | Load or resynchronize visibility and enabled flags |
| `status.get` | Read status values and current live control values |
| `config.get`, `config.patch` | Load and save persistent settings |
| `control.set` | Apply an immediate slider, toggle, or picker value |
| `action.invoke` | Execute a button, action form, or map object action |
| `map.get` | Read a map snapshot or delta |
| `history.get` | Read chart history |
| `agps.chunk`, `agps.error` | Return downloaded bytes or a download failure |
| `agps.location`, `agps.location_error` | Return one phone fix or a location failure |

Device event types are `ui_state`, `message`, `agps_request`, and `agps_location_request`. Each shares the same sequence counter.

## BLE transport

| GATT item | UUID | Use |
|---|---|---|
| Service | `cc5a0001-ee73-47b5-a375-27983ce8da84` | Advertise this service for discovery |
| Request | `cc5a0002-ee73-47b5-a375-27983ce8da84` | Encrypted write with response |
| Reply | `cc5a0003-ee73-47b5-a375-27983ce8da84` | Indications for RPC replies |
| Event | `cc5a0004-ee73-47b5-a375-27983ce8da84` | Indications for device-initiated events |

Grant access only to the encrypted, bonded owner. Handle initial pairing in iOS Settings. After connecting, the app subscribes to replies, calls `device.describe`, subscribes to events, loads any descriptor pages and configuration, then calls `ui.state`.

Every message starts with a four-byte unsigned little-endian body length, followed by 1–4,096 bytes of UTF-8 JSON. Fragment the complete frame to the negotiated characteristic payload size, capped at 244 bytes. Keep frames contiguous within each characteristic. If the controller allows one outstanding indication, wait for confirmation before sending the next indication. Replies and events have independent reassembly buffers. The app runs one RPC at a time and uses the request timers described under Setup and recovery. Prefer sending replies promptly even when events are queued. Do not drain a long telemetry queue before replying to a request.

Request IDs are positive unsigned 32-bit integers. They increase within a connection and may have gaps. The app reserves IDs across launches because iOS can keep the physical link open after the app disconnects locally. Repeating the most recent completed ID can replay its previous reply without executing the operation twice. Reject older IDs with `stale_request`. Reset firmware request deduplication on physical disconnect. The app does not replay interrupted commands across reconnects.

Requests contain `v: 1`, `id`, `method`, and an optional `params` object. Omit `params` for methods that take no arguments. Use snake_case keys in descriptors, replies, and events. The map and chart sections document the mixed-case request keys emitted by build 15.

```json
{"v":1,"id":42,"method":"device.describe"}
```

Reply with `v`, the same `id`, and either `result` or `error`. An error carries a machine-readable `code`, a human-readable `message`, and optional field errors keyed by setting ID in `fields`. A reply may carry an additional overlay message at the envelope level.

```json
{"v":1,"id":43,"result":{"revision":"c7","values":{"threshold":42}},"message":{"text":"Settings saved.","severity":"success","dismiss":"automatic"}}
```

## Descriptor and revision

`device.describe` returns `protocol_major`, `protocol_minor`, `schema_major`, `schema_minor`, `device_type`, `name`, `revision`, and the ordered `tabs`. The first page may omit `tabs` if it supplies a continuation cursor. The assembled descriptor must have at least one tab and a nonempty name. Tabs specify `id`, `label`, optional SF Symbol `symbol`, and `kind`. Tab, group, subsection, and item labels must be nonempty.

- A `content` tab has `groups` (sections). A group has `id`, `label`, optional `items`, and optional `subsections`. Each subsection has `id`, `label`, `items`, and optional `collapsible`. The app starts collapsible subsections closed. One subsection level is supported.
- A `map` tab has a `map` object, with a required positive `refresh_interval_ms`, optional `follow_marker_id`, optional `center` (`latitude` and `longitude` in degrees), and optional `span_degrees` (greater than 0 and no more than 180). Supply only `map` for map tabs and only `groups` for content tabs. Coordinates are within latitude −90…90 and longitude −180…180. Refresh intervals are positive integers up to 2,147,483,647 milliseconds.
- All tab, group, subsection, and item IDs share a namespace. Use stable, nonempty IDs of at most 96 UTF-8 bytes.

To page the descriptor, include a nonempty `revision` and `next_cursor` in the describe result. Call `ui.describe_page` with `revision` and `cursor`. Each result contains `revision`, `tabs`, and optional `next_cursor`. Keep every page on the same revision. A content tab can continue in the immediately following fragment with the same ID, label, symbol, and kind and additional complete groups. Keep individual groups within one page. End by omitting `next_cursor` or sending null. Cursors are opaque, nonempty, at most 256 UTF-8 bytes, and cannot repeat within an exchange. The app allows up to 128 continuation cursors.

### Descriptor revision and conditional retrieval

A 1.4 device sets `schema_major: 1` and `schema_minor: 4`. Every full describe result, including a single-page result, includes a `revision`. Use the first 16 bytes of a SHA-256 digest encoded as unpadded base64url for a 22-character revision token.

Compute the digest over a deterministic serialization of the **complete** UI descriptor before pagination. Include the protocol and schema versions, device type, device name, ordered tabs, and all descriptor fields. Exclude the revision itself, cursors, and live snapshots. The revision must stay the same across reboots and pagination changes when the descriptor is identical. Recompute it when descriptor content changes, including device name, constraints, or available controls. Precompute it where practical so a match avoids building or serializing the descriptor. The app compares the token as an opaque string.

Current settings values, live readings, map objects, chart samples, and visible/enabled flags continue to use their existing requests and event channels. Include a setting's effect in the revision only if it changes the descriptor.

### Conditional describe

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

The app caches only complete, validated 1.4 descriptors of up to 1 MiB, scoped to the iOS identifier of the selected BLE device. It uses a cached descriptor after the connected device confirms that exact revision. A missing, unreadable, or invalid cache triggers a full load. A mismatched `unchanged` reply triggers one unconditional retry when a cache entry exists. For compatibility with older firmware, a conditional request rejected as `invalid_request`, `invalid_params`, or `unknown_parameter` is retried without `if_revision`. A 1.4 full descriptor with a missing or invalid token can still load, with caching disabled for that reply. A paged descriptor must supply a nonempty revision.

### Setup and recovery

On both cache hits and full loads, the app subscribes to events and reads `ui.state` before enabling controls. It calls `config.get` during setup only when the descriptor has saved settings. The selected tab fetches its own status, map data, or history after setup. The app reconnects automatically after an unexpected disconnect and clears unsaved edits and transient form state.

ESP32BLE 1.4 allows up to 15 seconds for each connection, discovery, or subscription callback. During a request, write acknowledgements and reply fragments renew the 12-second inactivity timer, with a 45-second cap for a single request and a 120-second cap for all connection setup. A fragmented event must finish within 12 seconds of the first incomplete fragment. The app disconnects on malformed event frames or a stalled RPC. It reports the stage and failing request when setup stalls. The `BLESetup` log category records setup stages, descriptor cache hits, and the number of descriptor pages transferred.

## Controls, values, and mutations

| Item kind | Supported `type` or `mark` | Data or action |
|---|---|---|
| `status` | `text`, `integer`, `decimal`, `toggle`, `choice`, `metric`, `badge`, `gauge`, `progress` | `status.get` |
| `setting` | `text`, `multiline`, `integer`, `decimal`, `toggle`, `choice`, `slider`, `stepper` | `config.get` and `config.patch` |
| `live` | `slider`, `toggle`, `choice` | Read from `status.get`. Write with `control.set` on slider release, switch tap, or picker selection. |
| `action` | No type | `action.invoke` |
| `chart` | `mark` of `line`, `area`, `bar`, or `point` | `history.get` |

Items require `id`, `label`, and `kind`. Optional fields include `unit`, `help`, `symbol`, `emphasis` (`success`, `warning`, or `error`), positive `refresh_interval_ms`, and `max_length` for text. Slider, stepper, gauge, and progress items require finite numeric `min` and `max` with `min < max`. A stepper requires positive `step`; sliders may omit it for continuous input. Steps cannot exceed the range width. Choices for saved and live pickers are a nonempty array of distinct strings or integers. Status refresh intervals apply while their tab and subsection are open. Without an interval, refresh is on open and manual refresh. Set an interval on a live slider to keep its current reading refreshed.

Use `optional: true` for display-only `status`, `chart`, or extension `display` items that an app can safely omit when unsupported. Keep controls required. The app rejects unknown required content and incompatible schema versions before enabling controls.

| RPC | Parameters | Result |
|---|---|---|
| `status.get` | None | `values` keyed by status or live item ID, optional `stale` array of IDs. Use null for unavailable readings. |
| `config.get` | None | Opaque `revision` and `values` keyed by setting ID |
| `config.patch` | `revision`, edited `values` | New `revision` and complete saved `values` |
| `control.set` | `control` (live item ID), `value` (number for sliders, boolean for toggles, declared string or integer for pickers) | Accepted `value`, in the same type |
| `action.invoke` | `action`, plus `tab` and `object` for a map action | An object, which can be empty |

Apply a configuration patch atomically, including edits from different tabs. For invalid settings use `invalid_config` with field errors. Return `revision_conflict` if the submitted revision is stale. Check command authorization and current availability on the ESP before executing. An action can take effect even if the link drops before its reply reaches the phone.

Values are JSON strings, signed integers, finite numbers, booleans, or null, as appropriate to the item. Saved text limits are measured in characters by the client. Temporary action inputs have a separate UTF-8 byte limit. With multiple visible live or status items, the app polls the entire `status.get` snapshot at the shortest configured interval. A failed refresh marks existing values stale. The Save button appears for pending saved-setting edits and commits them across tabs. On `revision_conflict`, the app reloads the device's settings and presents the pending edits for review.

### Runtime toggle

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

### Runtime choice picker

Declare `kind: "live"` and `type: "choice"` with a nonempty `choices` array of distinct JSON strings or integers. The picker preserves descriptor order and displays the values themselves, with an optional `unit` suffix. The following options illustrate the format.

```json
{"id":"unpause_after","kind":"live","type":"choice","label":"Unpause after","choices":["5 minutes","15 minutes","Until resumed"]}
{"v":1,"id":62,"result":{"values":{"unpause_after":"5 minutes"}}}
{"v":1,"id":63,"method":"control.set","params":{"control":"unpause_after","value":"15 minutes"}}
{"v":1,"id":63,"result":{"value":"15 minutes"}}
```

Return the current declared choice in `status.get` whenever the picker should be usable. A missing, null, or undeclared value makes it unavailable. A changed selection sends `control.set` immediately. It creates no settings draft and requires no Save. Validate authorization, availability, and exact membership in `choices`, including the JSON type. Apply the choice at runtime and return the actual choice from the same list. A rejected request leaves the previous confirmed choice in place. Use `ui_state` to change whether the picker is visible or enabled, and use an optional `refresh_interval_ms` if its value can change outside the app.

Keep the descriptor at schema 1.4 and recompute its revision after adding the picker. Deploy ESP32BLE build 16 or later before advertising it. Older builds can reject the descriptor.

### Temporary action inputs

An inline `kind: "action"` may include an ordered `inputs` array. An absent or empty array preserves the ordinary action button. Each entry contains:

| Field | Meaning |
| --- | --- |
| `id` | Stable ID unique within this action, up to 96 UTF-8 bytes |
| `label` | Short field label |
| `type` | `text` for a single line or `multiline` for longer text |
| `required` | Optional boolean. When true, the field must contain non-whitespace text |
| `max_length` | Optional positive upper limit in UTF-8 bytes |

```json
{
  "id": "send_message",
  "kind": "action",
  "label": "Send message",
  "symbol": "paperplane",
  "inputs": [
    {"id": "recipient", "label": "Recipient", "type": "text", "required": true, "max_length": 9},
    {"id": "text", "label": "Message", "type": "text", "required": true, "max_length": 67}
  ]
}
```

Fields appear directly above the action button. The app holds their values in memory while the form is open. Edits do not call the ESP or appear in the configuration draft. A successful action clears the form. A rejected request keeps the draft available for correction.

#### Submit the action

Tapping the action button submits the nonempty fields together in one `action.invoke` request. Values are strings, keyed by input ID. Optional empty values are omitted. An ordinary action omits `inputs` in the request.

```json
{"v":1,"id":5,"method":"action.invoke","params":{"action":"send_message","inputs":{"recipient":"OK2DDS-7","text":"Test"}}}
```

Validate the request in firmware before executing. Return `invalid_action_input` with `error.fields` keyed by input ID to show errors next to their respective fields. Firmware can enforce domain rules such as a callsign format or allowed characters.

```json
{"v":1,"id":5,"error":{"code":"invalid_action_input","message":"Check the message.","fields":{"recipient":"Enter a valid callsign."}}}
```

Keep submitted inputs separate from persistent settings. Execute once per request under the existing request deduplication rules. If delivery is interrupted, the app reports an unknown outcome and does not replay the action.

## Device state and overlays

`ui.state` returns a complete snapshot of visibility and enabled flags, with the event sequence represented by the snapshot. Unlisted IDs are visible and enabled. Set flags on items, groups, or subsections. Parent flags affect descendants. The app discards an unsaved edit if the device hides or disables that setting.

```json
{"event_sequence":6,"states":{"manual_threshold":{"visible":false,"enabled":false}}}
```

If a snapshot spans pages, return `next_cursor` and implement `ui.state_page` with `event_sequence` and `cursor` parameters. Return the same sequence on every page, with distinct state IDs across pages. Pin the snapshot until its final page.

Immediately send a complete event frame on the event characteristic when state changes or a foreground notice occurs. Use positive, strictly increasing unsigned 32-bit `sequence` values with no gaps in a physical connection's event stream. A snapshot at sequence 0 represents a stream with no events yet. Increment for every emitted event, including messages and both GPS assistance requests. Reset the event counter on physical disconnect.

```json
{"v":1,"sequence":7,"type":"ui_state","states":{"manual_threshold":{"visible":true,"enabled":true}}}
```

```json
{"v":1,"sequence":8,"type":"message","message":{"text":"Battery below 20%.","severity":"warning","dismiss":"manual"}}
```

State events replace both flags for each listed ID. Each omitted flag defaults to true. The app ignores duplicate or older sequence numbers and fetches a new snapshot when it detects a gap. It buffers up to 64 events during state recovery and can disconnect if the buffer overflows or three resynchronization attempts fail to close the gap. A snapshot recovers visibility and enabled flags. One-shot events such as notices or GPS requests are handled on receipt and are never restored from a state snapshot. For conditions that matter after reconnect, also report them as status.

Message `text` is required. Empty text is ignored. `severity` may be `success`, `info`, `warning`, or `error`. `dismiss` may be `automatic` or `manual`. Supply both optional fields when presentation matters. By default, message events and successful reply messages are informational and auto-dismiss. Error reply messages default to error severity and manual dismissal. Build 15 shows automatic overlays for four seconds. The foreground device screen queues up to 64 overlays in arrival order, merges consecutive duplicates, discards excess notices, and clears the queue when it becomes inactive. The app animates messages above the tab bar and keeps controls usable. Dismissal is local.

## Map snapshots and changes

`map.get` requests `tab`, optional `afterRevision`, and optional `cursor`. The first fetch of a new snapshot omits the revision and cursor. **Build 15 sends `afterRevision`**. Some firmware and earlier documentation use `after_revision`. Accept both spellings in firmware for interoperability. Keep sending snake_case reply keys. The app fetches only while the map tab is active, using its refresh interval. On a paged delta, each request repeats the original base revision and supplies the next cursor.

```json
{"revision":"m10","objects":[{"id":"shed","kind":"marker","label":"Workshop","detail":"Sensor and pump controller","symbol":"sensor.fill","coordinate":{"latitude":48.2,"longitude":16.3},"actions":[{"id":"inspect","label":"Check status"}]}],"removed":[]}
```

- A snapshot includes all current objects. A delta lists added or replaced objects in `objects` and deleted IDs in `removed`. If unchanged, return the same revision and empty arrays. If the revision is too old, return `revision_expired` or mark a complete replacement with `reset: true` on the first page.
- Keep `revision` fixed across the pages of a snapshot or delta. Return `next_cursor` on all but the final page. The app applies the result only after the last page.
- A marker uses `coordinate`; a circle uses `coordinate` and positive `radius_meters`; a trail or polygon uses `coordinates` with at least two or three points, respectively. A polygon is closed by the renderer. Keep object IDs stable and unique within a tab. Markers and areas require a `label` and may have `detail`, `symbol`, and `actions`. Trails are display-only.
- For large trails and polygons, split coordinates across pages. The first piece has full object metadata and starts at `geometry_offset: 0` (or omits it). Subsequent pieces carry the same `id` and `kind`, a `geometry_offset` equal to the number of points already sent, and the next `coordinates`. In a delta, a changed geometry is sent as a complete replacement, possibly split across pages.
- A larger optional `z_index` draws above a smaller one in the same layer. Its default is zero. At equal indices use insertion order. Markers draw above shapes. A tap opens the topmost selectable object. Optional `emphasis` uses the status emphasis values. Map object IDs are at most 96 UTF-8 bytes and must be nonempty. The final map is limited to 512 objects and 30,000 geometry points. The incoming exchange is limited to 2,048 object entries or geometry fragments, 512 removal entries, and 30,000 geometry points. An ID cannot appear in both the replacements and removals of one exchange.
- Map action IDs must be unique on their object. The app sends the selected map tab and object IDs with the action ID. Reject stale or unauthorized actions in firmware. An optional `follow_marker_id` offers a Follow button once the marker is present.

## Chart history

`history.get` takes `chart`, optional `fromMs` and `toMs` (inclusive Unix milliseconds), and optional `revision` and `cursor` for continuation. **Build 15 sends `fromMs` and `toMs`**. Accept those keys and the earlier documented `from_ms` and `to_ms` spellings in firmware. Reply with snake_case. With no range, return a useful recent viewport, such as one hour, plus full retained bounds. For an explicit range, return coverage clipped to the retained bounds, with one sample per timestamp. Continuation requests repeat the original range and add the returned revision and cursor.

```json
{"revision":"h24","oldest_ms":1770000000000,"newest_ms":1770086400000,"from_ms":1770082800000,"to_ms":1770086400000,"samples":[{"time_ms":1770082800000,"value":21.4}],"next_cursor":null}
```

Each page repeats the nonempty revision, retained bounds, and coverage of the query. Require `0 <= oldest_ms <= from_ms <= to_ms <= newest_ms <= 253402300799999`. Use UTC Unix milliseconds and finite numeric values. A covered window may have no samples. Any samples must have unique timestamps within the coverage, across all pages. The app requests older windows as the user pans and accepts up to 20,000 samples per query. Keep each response within the BLE frame limit. When the descriptor supplies a refresh interval, the app refreshes the current history query while its tab is selected.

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

## Firmware bring-up and verification

1. Advertise the API service and expose the three characteristics with owner-only access.
2. Load the example descriptor. For a minimal runtime-toggle device, keep just the live toggle item. Implement `device.describe`, `ui.state` with `{"event_sequence":0,"states":{}}` for a new connection, `status.get` with the initial boolean, and `control.set`. Return the new boolean after each write. Add `config.get` and `config.patch` if you advertise saved controls.
3. Implement the action, map, history, and GPS assistance methods required by the features the firmware exposes. Verify each operation and its error path.
4. Verify one reply and one concurrent push, a device state change that hides a draft field, a paged map snapshot and delta, and a chart window older than the first viewport. Verify that a transient request expires cleanly if the link drops before completion.

Verify conditional descriptor loading separately.

1. Connect without a cache and verify that the full descriptor loads.
2. Reconnect with the same revision. Verify that only the short describe response is sent and the app reads fresh state.
3. Change a UI field and reconnect. Verify that the new revision triggers a full transfer, including continuation pages.
4. Exercise a restart and a device downgrade or legacy connection. Verify that identical 1.4 firmware returns the same token and earlier firmware still loads its full descriptor.
