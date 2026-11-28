# ESP32BLE UI schema 1.3

Schema 1.3 adds temporary inputs to inline actions. It uses the [1.2 BLE transport and UI contract](ui-schema-1.2.md) for everything else, including service UUIDs, framing, event delivery, configuration and pagination. A 1.3 descriptor reports `schema_major: 1` and `schema_minor: 3`; the BLE API version stays 1.1.

Validate descriptors and pages with the [1.3 JSON Schema](ui-schema-1.3.schema.json). See the [complete example descriptor](ui-schema-1.3.example.json).

## Declare an action form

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

## Submit the action

Tapping the action button submits the nonempty fields together in one `action.invoke` request. Values are strings, keyed by input ID. Optional empty values are omitted. An ordinary action omits `inputs` in the request.

```json
{"v":1,"id":5,"method":"action.invoke","params":{"action":"send_message","inputs":{"recipient":"OK2DDS-7","text":"Test"}}}
```

Validate the request in firmware before executing. Return `invalid_action_input` with `error.fields` keyed by input ID to show errors next to their respective fields. Firmware can enforce domain rules such as a callsign format or allowed characters.

```json
{"v":1,"id":5,"error":{"code":"invalid_action_input","message":"Check the message.","fields":{"recipient":"Enter a valid callsign."}}}
```

Keep submitted inputs separate from persistent settings. Execute once per request under the existing request deduplication rules. If delivery is interrupted, the app reports an unknown outcome and does not replay the action.

## Compatibility

ESP32BLE 1.3 accepts schema **1.2** and **1.3**. It also reads the same `inputs` extension from existing 1.2 firmware, including the APRS tracker. New firmware using action forms should advertise 1.3 so older apps reject the descriptor before displaying a button they cannot submit correctly.
