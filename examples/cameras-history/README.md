# Cameras recording history

Add `index.html`, `cameras.js`, and `cameras.css` to a native screen package and merge the example fragment into its manifest. Replace the placeholder Home Assistant entity with an authorized camera. The history alias can use `synology` or `recordingService`. The live and recording aliases are independent, so a screen can use Home Assistant for live playback and Surveillance Station for the same camera’s recordings.

On an iPhone or iPad with Media v1, open the screen’s Settings, then **Recording Sources**. For Surveillance Station, enter a certificate-validated HTTPS origin and the camera's numeric Surveillance Station ID. Use a dedicated, read-only account that can play recordings for the selected camera. If the LAN uses a private leaf certificate, enter its independently verified SHA-256 fingerprint. A remote origin uses HTTPS with a publicly trusted certificate or a separately verified fingerprint. The connector uses direct access to the configured origin and does not start a relay or make router changes. The source zone controls the day and hour labels.

To verify the neutral path, change the history provider to `recordingService` and use the HTTPS reference fixture. To verify a bundled asset, add a compatible MP4 to the package and call `screenpunk.media.mount(element, {asset: "clip.mp4"})`. This path works offline.

## API v1

- iPhone and iPad share a twelve-player limit across `screenpunk.media` and `screenpunk.cameras`. Use `await screenpunk.media.maxPlayers()` or `await screenpunk.cameras.maxPlayers()` to size the grid for the target runtime. Each visible mount uses one slot. Disposing it releases the slot. Live status is based on decoded frames, with `frameTime` available for diagnostics.
- Ask `await screenpunk.media.supported()` before offering the feature. Older hosts can keep using `screenpunk.cameras` for live playback.
- `describe(aliasOrAsset)` returns effective operations and the source time zone when configured.
- `calendar(alias, instant)` returns the source-local day, its actual hours, and the time zone. Pass UTC Unix seconds. Repeated hours have distinct UTC starts.
- `coverage(alias, {from, to, cursor})` returns half-open UTC intervals. `recordings` with the same arguments returns recording IDs and UTC intervals. Advance through `nextCursor`. Incomplete results and outstanding pages cannot establish an empty time range. Recording IDs are opaque, short-lived and scoped to the device’s current grant.
- `mount(element, aliasOrAsset, {recordingId, autoplay, onState})` mounts into an empty, fully visible rectangle. Put screen controls outside the rectangle. The handle provides `play()`, `pause()`, `seek({seconds})`, `seek({instant})`, `goLive()`, `state()`, `onState(fn)`, and `dispose()`. The runtime exposes the actual position and current seekable ranges. A live feed can report DVR once its player exposes a seekable window. Unsupported hosts, revoked grants, and expired recording IDs surface as errors.

## HTTPS reference fixture

Generate a seekable test MP4, provide a TLS certificate and key outside the repo, and run `node examples/cameras-history/reference-service.mjs`. The fixture reads `MEDIA_CLIP`, `MEDIA_CERT`, `MEDIA_KEY`, and `MEDIA_BEARER` from its process environment. Provide a random beta-only bearer and enter it in device Settings. Use `screenpunk-reference` as the resource ID. The default bind address is loopback on port 9443. Set `MEDIA_BIND` to a reachable interface for physical-device tests and use a certificate that matches the endpoint entered on the device. The fixture offers two synthetic clips separated by a gap. Configure `MEDIA_CLIP_SECONDS` to match the supplied MP4.

Before broadening a beta, verify both DST transitions, expiry between browsing and playback, seek at the edge of a DVR window, playback after credential renewal, a revoked grant during playback, and recording playback from the intended NAS on both device classes. The NAS must return recording timestamps and AVFoundation-compatible byte-range MP4. MJPEG multipart streams require a separate decoder.

### Fullscreen live gallery on iPhone and iPad

Mount each live feed once, inside its own card. Place the cards as siblings in grid order and give each mount a stable source identity and numeric default order. The app registers the gallery in **Screens → the installed screen → Reorder feeds**. Moving a feed moves the whole card and updates fullscreen swipe order. **Fullscreen toolbar** controls Refresh and, when available, History. Minimize is always available.

A camera opts into History with the fourth argument to `screenpunk.cameras.mount`. The `history.source` is a manifest media alias declaring `coverage`, `recordings`, and `playback`. The existing per-source grants apply to every media request. The callback receives the selected live camera descriptor, the recording alias, and an asynchronous return action.

```js
const live = { kind: "homeAssistant", connection: "home", entityId: "camera.example" };
const handle = screenpunk.cameras.mount(tile, live, renderStatus, {
  controls: "gallery", label: "Example", order: 0,
  history: {
    source: "example-recordings",
    onOpen({ camera, source, close }) {
      // This function belongs to the screen. Keep the live mounts registered.
      showHistoryPanel(camera, source, async () => {
        historyPlayer?.dispose();
        hideHistoryPanel();
        await close();
      });
    }
  }
});
```

Present the panel in the same document. Give it a visible, accessible Back to live control, move focus into the panel on open, and restore focus on return. The host releases gallery players before delivering the action, so the recording player can use a decoder even from a full grid. Closing restores the selected fullscreen feed and resumes the other live mounts. Disposing the selected mount while in History dismisses the session to the remaining grid. Older hosts ignore the optional history declaration. The screen can retain its existing entry point to History.
