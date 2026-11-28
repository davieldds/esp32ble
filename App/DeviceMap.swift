import CoreLocation
import MapKit
import SwiftUI

struct DeviceMap: View {
    let bluetooth: Bluetooth
    let tab: DeviceTab
    let definition: MapDefinition
    let selected: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var locationManager = CLLocationManager()
    @State private var data = MapData()
    @State private var camera: MapCameraPosition = .rect(.world)
    @State private var cameraInitialized = false
    @State private var triedLocationFallback = false
    @State private var showLocationSettings = false
    @State private var following = false
    @State private var detailID: String?
    @State private var failure: String?

    private var currentMarker: MapObject? {
        data.objects.first { $0.kind == "marker" && $0.id == definition.followMarkerId }
    }

    private var detail: MapObject? { data.objects.first { $0.id == detailID } }
    private var active: Bool { selected && bluetooth.ready && scenePhase == .active }

    var body: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if selected { UserAnnotation() }
                ForEach(data.drawingOrder.filter { $0.kind != "marker" }) { object in
                    shape(object)
                }
                ForEach(data.drawingOrder.filter { $0.kind == "marker" }) { object in
                    if let center = object.coordinate {
                        Annotation(object.label ?? "", coordinate: center.location, anchor: .center) {
                            Button { detailID = object.id } label: {
                                Image(systemName: deviceSymbol(object.symbol, fallback: "mappin"))
                                    .font(.headline)
                                    .frame(width: 38, height: 38)
                                    .foregroundStyle(.white)
                                    .background(emphasisColor(object.emphasis), in: Circle())
                                    .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(object.label ?? "Map marker")
                            .accessibilityHint("Shows map object details")
                        }
                    }
                }
            }
            .simultaneousGesture(SpatialTapGesture().onEnded { select(at: $0.location, proxy: proxy) })
        }
        .onChange(of: camera.positionedByUser) { _, byUser in
            if byUser {
                following = false
                cameraInitialized = true
            }
        }
        .onChange(of: currentMarker?.coordinate) { _, _ in
            if following { followMarker() }
        }
        .overlay(alignment: .topLeading) {
            if let failure {
                Label(failure, systemImage: "wifi.exclamationmark")
                    .font(.footnote).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding()
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: 8) {
                Button("My Location", systemImage: camera.followsUserLocation ? "location.fill" : "location") {
                    centerOnUser()
                }
                .buttonStyle(.glass)
                .accessibilityHint("Centers the map on your iPhone")
                if currentMarker != nil {
                    Button(following ? "Stop Following" : "Follow", systemImage: following ? "location.fill" : "location") {
                        following.toggle()
                        if following { followMarker() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            if let detail {
                MapObjectDetail(object: detail, disabled: bluetooth.busy || !bluetooth.stateSynchronized,
                                close: { detailID = nil }) { action in
                    Task {
                        await bluetooth.invoke(action.label,
                                               parameters: ActionParameters(action: action.id, tab: tab.id, object: detail.id))
                    }
                }
            }
        }
        .alert("Location Access Unavailable", isPresented: $showLocationSettings) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check Location Services in Settings to center the map on your iPhone.")
        }
        .accessibilityActions {
            ForEach(data.drawingOrder.filter { $0.kind == "circle" || $0.kind == "polygon" }) { area in
                Button(area.label ?? "Map area") { detailID = area.id }
            }
        }
        .task(id: active) {
            guard active else { return }
            if locationManager.authorizationStatus == .notDetermined {
                locationManager.requestWhenInUseAuthorization()
            }
            await loadMap()
        }
    }

    @MapContentBuilder private func shape(_ object: MapObject) -> some MapContent {
        let tint = emphasisColor(object.emphasis)
        switch object.kind {
        case "trail":
            MapPolyline(coordinates: (object.coordinates ?? []).map(\.location))
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        case "circle":
            if let center = object.coordinate, let radius = object.radiusMeters {
                MapCircle(center: center.location, radius: radius).foregroundStyle(tint.opacity(0.24))
                MapCircle(center: center.location, radius: radius).stroke(tint, lineWidth: 2)
            }
        case "polygon":
            let points = (object.coordinates ?? []).map(\.location)
            MapPolygon(coordinates: points).foregroundStyle(tint.opacity(0.24))
            MapPolygon(coordinates: points).stroke(tint, lineWidth: 2)
        default: EmptyMapContent()
        }
    }

    private func select(at point: CGPoint, proxy: MapProxy) {
        let candidates = data.drawingOrder.reversed()
        if let marker = candidates.first(where: { object in
            guard object.kind == "marker", let center = object.coordinate,
                  let anchor = proxy.convert(center.location, to: .local) else { return false }
            return hypot(point.x - anchor.x, point.y - anchor.y) <= 22
        }) {
            detailID = marker.id
            return
        }
        guard let coordinate = proxy.convert(point, from: .local) else { return }
        detailID = candidates.first(where: { $0.contains(coordinate) })?.id
    }

    private func centerOnUser() {
        switch locationManager.authorizationStatus {
        case .denied, .restricted:
            showLocationSettings = true
            return
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        default:
            break
        }
        following = false
        cameraInitialized = true
        camera = .userLocation(fallback: camera.fallbackPosition ?? camera)
    }

    private func followMarker() {
        guard let center = currentMarker?.coordinate else { following = false; return }
        let span = camera.region?.span ?? startingSpan
        camera = .region(MKCoordinateRegion(center: center.location, span: span))
    }

    private var startingSpan: MKCoordinateSpan {
        let span = definition.spanDegrees ?? 0.02
        return MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)
    }

    private func loadMap() async {
        let session = bluetooth.generation
        repeat {
            do {
                var next = data
                do {
                    try await loadChanges(into: &next, session: session)
                } catch let failure as RPCFailure where failure.error.code == "revision_expired" && next.revision != nil {
                    next = MapData()
                    try await loadChanges(into: &next, session: session)
                }
                try bluetooth.checkSession(session)
                data = next
                if !cameraInitialized {
                    if !next.objects.isEmpty || definition.center != nil {
                        setInitialCamera(for: next.objects)
                        cameraInitialized = true
                    } else if !triedLocationFallback {
                        triedLocationFallback = true
                        camera = .userLocation(fallback: .rect(.world))
                    }
                }
                failure = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, bluetooth.generation == session else { return }
                failure = error.localizedDescription
            }
            do { try await Task.sleep(for: .milliseconds(definition.refreshIntervalMs)) }
            catch { return }
        } while !Task.isCancelled
    }

    private func setInitialCamera(for objects: [MapObject]) {
        if let center = definition.center {
            camera = .region(MKCoordinateRegion(center: center.location, span: startingSpan))
            return
        }
        var bounds = MKMapRect.null
        for object in objects {
            if let center = object.coordinate, let radius = object.radiusMeters, object.kind == "circle" {
                bounds = bounds.union(MKCircle(center: center.location, radius: radius).boundingMapRect)
            } else {
                for coordinate in object.coordinates ?? object.coordinate.map({ [$0] }) ?? [] {
                    let point = MKMapPoint(coordinate.location)
                    bounds = bounds.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
                }
            }
        }
        guard !bounds.isNull else { return }
        if bounds.size.width <= 1 && bounds.size.height <= 1, let center = objects.first?.coordinate {
            camera = .region(MKCoordinateRegion(center: center.location, span: startingSpan))
        } else {
            camera = .rect(bounds.insetBy(dx: -max(bounds.size.width * 0.12, 30),
                                          dy: -max(bounds.size.height * 0.12, 30)))
        }
    }

    private func loadChanges(into data: inout MapData, session: Int) async throws {
        let after = data.revision
        var pages = PageCursor(nil)
        var revision: String?
        var reset = after == nil
        var upserts: [MapObject] = []
        var removed: [String] = []
        var pointCount = 0
        repeat {
            while bluetooth.busy {
                try await Task.sleep(for: .milliseconds(50))
            }
            try bluetooth.checkSession(session)
            let cursor = try pages.next()
            let page: MapPage = try await bluetooth.request("map.get", MapParameters(tab: tab.id, afterRevision: after, cursor: cursor))
            if let revision {
                guard revision == page.revision else { throw LinkError.malformed }
            } else {
                revision = page.revision
                reset = reset || page.reset == true
            }
            pointCount += page.objects.reduce(0) { $0 + ($1.coordinates?.count ?? 0) }
            upserts += page.objects
            removed += page.removed ?? []
            guard pointCount <= 30_000, upserts.count <= 2_048, removed.count <= 512 else { throw LinkError.malformed }
            pages.cursor = page.nextCursor
        } while pages.cursor != nil
        guard let revision else { throw LinkError.malformed }
        try data.apply(revision: revision, objects: upserts, removed: removed, reset: reset)
    }
}

private struct MapObjectDetail: View {
    let object: MapObject
    let disabled: Bool
    let close: () -> Void
    let invoke: (MapAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(object.label ?? "Map object",
                      systemImage: deviceSymbol(object.symbol, fallback: object.kind == "marker" ? "mappin" : "map"))
                    .font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark", action: close).labelStyle(.iconOnly)
            }
            if let detail = object.detail { Text(detail).font(.subheadline) }
            if let actions = object.actions, !actions.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(actions) { action in
                            Button(action.label) { invoke(action) }.buttonStyle(.bordered)
                                .disabled(disabled)
                        }
                    }
                }
            }
        }
        .padding()
        .background(.regularMaterial)
    }
}

private extension Coordinate {
    var location: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

private extension MapObject {
    func contains(_ point: CLLocationCoordinate2D) -> Bool {
        switch kind {
        case "circle":
            guard let center = coordinate, let radius = radiusMeters else { return false }
            return CLLocation(latitude: point.latitude, longitude: point.longitude)
                .distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude)) <= radius
        case "polygon":
            guard let coordinates, let last = coordinates.last else { return false }
            let test = MKMapPoint(point)
            let width = MKMapRect.world.size.width
            func relative(_ coordinate: Coordinate) -> (x: Double, y: Double) {
                let projected = MKMapPoint(coordinate.location)
                let x = (projected.x - test.x).remainder(dividingBy: width)
                return (x, projected.y - test.y)
            }
            var inside = false
            var previous = relative(last)
            for coordinate in coordinates {
                let next = relative(coordinate)
                if (previous.y > 0) != (next.y > 0),
                   previous.x + (next.x - previous.x) * (-previous.y) / (next.y - previous.y) > 0 {
                    inside.toggle()
                }
                previous = next
            }
            return inside
        default: return false
        }
    }
}
