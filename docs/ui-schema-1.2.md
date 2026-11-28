# ESP32BLE UI schema 1.2

This contract lets an ESP32 supply the interface for its device screen in ESP32BLE. This document describes **UI schema 1.2**. See [schema 1.3](ui-schema-1.3.md) for temporary action inputs and app compatibility. It uses the BLE API major version **1** and the same framing as earlier firmware. Report protocol minor **1** for this contract. The renderer is shared by all device types.

Use the [descriptor JSON Schema](ui-schema-1.2.schema.json) to validate each descriptor response and the [example](ui-schema-1.2.example.json) as a starting point. The app also checks constraints that span pages, such as unique IDs and valid numeric ranges.

## BLE transport

| GATT item | UUID | Use |
|---|---|---|
| Service | `cc5a0001-ee73-47b5-a375-27983ce8da84` | Advertise this service for discovery |
| Request | `cc5a0002-ee73-47b5-a375-27983ce8da84` | Encrypted write with response |
| Reply | `cc5a0003-ee73-47b5-a375-27983ce8da84` | Indications for RPC replies |
| Event | `cc5a0004-ee73-47b5-a375-27983ce8da84` | Indications for device-initiated events |

Grant access only to the encrypted, bonded owner. Handle initial pairing in iOS Settings. After connecting, the app subscribes to replies, calls `device.describe`, subscribes to events, loads any descriptor pages and configuration, then calls `ui.state`.

Every message starts with a four-byte unsigned little-endian body length, followed by 1–4,096 bytes of UTF-8 JSON. Fragment the complete frame to the negotiated characteristic payload size, capped at 244 bytes. Keep frames contiguous within each characteristic. If the controller allows one outstanding indication, wait for confirmation before sending the next indication. Replies and events have independent reassembly buffers. The app runs one RPC at a time and uses a 12-second request timeout. Prefer sending replies promptly even when events are queued. Do not drain a long telemetry queue before replying to a request.

Request IDs are positive 32-bit integers. They increase within a connection and may have gaps. Repeating the most recent completed ID can replay its result. Reject older IDs with `stale_request`. Reset firmware request deduplication on physical disconnect. The app does not replay interrupted commands across reconnects.

```json
{"v":1,"id":42,"method":"device.describe"}
```

Reply with `v`, the same `id`, and either `result` or `error`. An error carries a machine-readable `code`, a human-readable `message`, and optional field errors keyed by setting ID in `fields`. A reply may carry an additional overlay message at the envelope level.

```json
{"v":1,"id":43,"result":{"revision":"c7","values":{"threshold":42}},"message":{"text":"Settings saved.","severity":"success","dismiss":"automatic"}}
```

## Descriptor and controls

`device.describe` returns `protocol_major`, `protocol_minor`, `schema_major`, `schema_minor`, `device_type`, `name`, and the ordered `tabs`. Tabs specify `id`, `label`, optional SF Symbol `symbol`, and `kind`.

- A `content` tab has `groups` (sections). A group has `id`, `label`, optional `items`, and optional `subsections`. Each subsection has `id`, `label`, `items`, and optional `collapsible`. The app starts collapsible subsections closed. One subsection level is supported.
- A `map` tab has a `map` object, with positive `refresh_interval_ms`, optional `follow_marker_id`, optional `center` (`latitude` and `longitude` in degrees), and optional `span_degrees` (greater than 0 and no more than 180).
- All tab, group, subsection, and item IDs share a namespace. Use stable, nonempty IDs of at most 96 UTF-8 bytes.

To page the descriptor, include a nonempty `revision` and `next_cursor` in the describe result. Call `ui.describe_page` with `revision` and `cursor`. Each result contains `revision`, `tabs`, and optional `next_cursor`. Keep every page on the same revision. A content tab can continue in the immediately following fragment with the same ID, label, symbol, and kind and additional complete groups. Keep individual groups within one page. End by omitting `next_cursor` or sending null. Cursors are opaque, nonempty, at most 256 UTF-8 bytes, and cannot repeat within an exchange. The app allows up to 128 continuation cursors.

| Item kind | Supported `type` or `mark` | Data or action |
|---|---|---|
| `status` | `text`, `integer`, `decimal`, `toggle`, `choice`, `metric`, `badge`, `gauge`, `progress` | `status.get` |
| `setting` | `text`, `multiline`, `integer`, `decimal`, `toggle`, `choice`, `slider`, `stepper` | `config.get` and `config.patch` |
| `live` | `slider` | Read from `status.get`. Write once on release with `control.set` |
| `action` | No type | `action.invoke` |
| `chart` | `mark` of `line`, `area`, `bar`, or `point` | `history.get` |

Items require `id`, `label`, and `kind`. Optional fields include `unit`, `help`, `symbol`, `emphasis` (`success`, `warning`, or `error`), positive `refresh_interval_ms`, and `max_length` for text. Slider, stepper, gauge, and progress items require finite numeric `min` and `max` with `min < max`. A stepper requires positive `step`; sliders may omit it for continuous input. Steps cannot exceed the range width. Choices for settings are a nonempty array of distinct strings or integers. Status refresh intervals apply while their tab and subsection are open. Without an interval, refresh is on open and manual refresh. Set an interval on a live slider to keep its current reading refreshed.

Use `optional: true` for display-only `status`, `chart`, or extension `display` items that an app can safely omit when unsupported. Keep controls required. The app rejects unknown required content and incompatible schema versions before enabling controls.

| RPC | Parameters | Result |
|---|---|---|
| `status.get` | None | `values` keyed by status or live item ID, optional `stale` array of IDs. Use null for unavailable readings. |
| `config.get` | None | Opaque `revision` and `values` keyed by setting ID |
| `config.patch` | `revision`, edited `values` | New `revision` and complete saved `values` |
| `control.set` | `control` (live item ID), numeric `value` | Accepted `value` |
| `action.invoke` | `action`, plus `tab` and `object` for a map action | An object, which can be empty |

Apply a configuration patch atomically, including edits from different tabs. For invalid settings use `invalid_config` with field errors. Return `revision_conflict` if the submitted revision is stale. Check command authorization and current availability on the ESP before executing. An action can take effect even if the link drops before its reply reaches the phone.

## Device state and overlays

`ui.state` returns a complete snapshot of visibility and enabled flags, with the event sequence represented by the snapshot. Unlisted IDs are visible and enabled. Set flags on items, groups, or subsections. Parent flags affect descendants. The app discards an unsaved edit if the device hides or disables that setting.

```json
{"event_sequence":6,"states":{"manual_threshold":{"visible":false,"enabled":false}}}
```

If a snapshot spans pages, return `next_cursor` and implement `ui.state_page` with `event_sequence` and `cursor` parameters. Return the same sequence on every page, with distinct state IDs across pages. Pin the snapshot until its final page.

Immediately send a complete event frame on the event characteristic when state changes or a foreground notice occurs. Use positive, strictly increasing unsigned 32-bit `sequence` values with no gaps in a physical connection's event stream. A snapshot at sequence 0 represents a stream with no events yet. Increment for every emitted event, of either type.

```json
{"v":1,"sequence":7,"type":"ui_state","states":{"manual_threshold":{"visible":true,"enabled":true}}}
```

```json
{"v":1,"sequence":8,"type":"message","message":{"text":"Battery below 20%.","severity":"warning","dismiss":"manual"}}
```

State events replace both flags for each listed ID. The app ignores duplicate or older sequence numbers, and fetches a new snapshot when it detects a gap. Do not rely on replaying old overlay notices. For events that matter after reconnect, also represent the condition as status. The app queues up to 64 overlays in arrival order, merges consecutive duplicates while they are still queued or visible, and discards excess notices. A dismissal only affects the local UI.

Message `text` is required. `severity` may be `success`, `info`, `warning`, or `error`. `dismiss` may be `automatic` or `manual`. Automatic overlays remain visible for an app-defined duration. Supply both optional fields when presentation matters. The app animates messages in and out at the bottom of the screen, above the tab bar, and keeps tabs and controls usable.

## Map snapshots and changes

`map.get` requests `tab`, an optional `after_revision`, and an optional `cursor`. The first fetch omits both. Return:

```json
{"revision":"m10","objects":[{"id":"shed","kind":"marker","label":"Workshop","detail":"Sensor and pump controller","symbol":"sensor.fill","coordinate":{"latitude":48.2,"longitude":16.3},"actions":[{"id":"inspect","label":"Check status"}]}],"removed":[]}
```

- A snapshot includes all current objects. A delta lists added or replaced objects in `objects` and deleted IDs in `removed`. If unchanged, return the same revision and empty arrays. If the revision is too old, return `revision_expired` or mark a complete replacement with `reset: true` on the first page.
- Keep `revision` fixed across the pages of a snapshot or delta. Return `next_cursor` on all but the final page. The app applies the result only after the last page.
- A marker uses `coordinate`; a circle uses `coordinate` and positive `radius_meters`; a trail or polygon uses `coordinates` with at least two or three points, respectively. A polygon is closed by the renderer. Keep object IDs stable and unique within a tab. Markers and areas require a `label` and may have `detail`, `symbol`, and `actions`. Trails are display-only.
- For large trails and polygons, split coordinates across pages. The first piece has full object metadata and starts at `geometry_offset: 0` (or omits it). Subsequent pieces carry the same `id` and `kind`, a `geometry_offset` equal to the number of points already sent, and the next `coordinates`. In a delta, a changed geometry is sent as a complete replacement, possibly split across pages.
- A larger optional `z_index` draws above a smaller one in the same layer. At equal indices use insertion order. Markers draw above shapes. A tap opens the topmost selectable object. The app accepts up to 512 objects and 30,000 geometry points per map.
- Map action IDs must be unique on their object. The app sends the selected map tab and object IDs with the action ID. Reject stale or unauthorized actions in firmware. An optional `follow_marker_id` offers a Follow button once the marker is present.

## Chart history

`history.get` takes `chart`, optional `from_ms` and `to_ms` (inclusive Unix milliseconds), and optional `revision` and `cursor` for continuation. With no range, return a useful recent viewport, such as one hour, plus full retained bounds. For an explicit range, return coverage clipped to the retained bounds, with one sample per timestamp. All timestamps are UTC Unix milliseconds.

```json
{"revision":"h24","oldest_ms":1770000000000,"newest_ms":1770086400000,"from_ms":1770082800000,"to_ms":1770086400000,"samples":[{"time_ms":1770082800000,"value":21.4}],"next_cursor":null}
```

Each page repeats the revision, retained bounds, and coverage of the query. A covered window may have no samples. Use stable timestamps and finite numeric values. The app requests older pages as the user pans, up to 20,000 samples per query. Keep each response within the BLE frame limit. When the descriptor supplies a refresh interval, the app refreshes the current history query while its tab is selected.

## Firmware bring-up

1. Advertise the API service and expose the three characteristics, with owner-only access enforced.
2. Return the example descriptor, backed by `ui.state`, `status.get`, and `config.get`.
3. Implement the requested map/history methods and mutation methods as needed for the advertised controls.
4. Verify one reply and one concurrent push, a device state change that hides a draft field, a paged map snapshot and delta, and a chart window older than the first viewport.
