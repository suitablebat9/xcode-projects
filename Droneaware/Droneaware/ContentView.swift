//
//  ContentView.swift
//  Droneaware
//
//
//

import SwiftUI
import MapKit
import Combine
import CoreLocation

// MARK: - Models

struct FeatureCollection: Decodable {
    let features: [Feature]
}

struct TrackResponse: Decodable {
    let mac: String
    let points: [TrackPoint]
}

struct TrackPoint: Decodable, Identifiable {
    let id = UUID()
    let lat: Double
    let lon: Double
    let altitude: Double?
    let timestamp: Double?
}

struct Feature: Decodable, Identifiable {
    let id: UUID
    let geometry: Geometry
    let properties: DroneProperties

    enum CodingKeys: String, CodingKey {
        case geometry
        case properties
    }

    init(id: UUID = UUID(), geometry: Geometry, properties: DroneProperties) {
        self.id = id
        self.geometry = geometry
        self.properties = properties
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.geometry = try container.decode(Geometry.self, forKey: .geometry)
        self.properties = try container.decode(DroneProperties.self, forKey: .properties)
    }
}

struct Geometry: Decodable {
    let type: String
    let coordinates: [Double] // [lon, lat]
}

struct DroneProperties: Decodable {
    let mac: String?
    let node_id: String?
    let ua_type: String?
    let faa_make: String?
    let faa_model: String?
    let serial_number: String?
    let drone_category: String?
    let alt_geo: Double?
    let ground_speed: Double?
    let heading: Double?
    let timestamp: Double?
    let flight_time_min: Double?
    let image_path: String?
    // Add more fields as needed matching your JSON
}

struct NodeResponse: Decodable {
    let nodes: [Node]
}

struct Node: Identifiable, Decodable {
    let id: String
    let lat: Double?
    let lon: Double?
    let name: String?
    let online: Bool?
    let last_seen: String?
    let fw_version: String?
    let elevation_agl_m: Double?
    let cpu_temp_c: Double?
    let ble_ok: Bool?
    let wifi_ok: Bool?

    private enum CodingKeys: String, CodingKey {
        case id = "node_id"
        case lat
        case lon
        case name = "nickname"
        case online
        case last_seen
        case fw_version
        case elevation_agl_m
        case cpu_temp_c
        case ble_ok
        case wifi_ok
    }
}

// MARK: - Fetchers
class DroneFetcher: ObservableObject {
    @Published var drones: [Feature] = []
    private let url = "https://droneaware.io/api/rid/live?min_lat=-90&min_lon=-180&max_lat=90&max_lon=180"
    func fetch() async {
        guard let url = URL(string: url) else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            print("=== Drone API Response ===")
            print(String(data: data, encoding: .utf8) ?? "Unable to decode response")
            let featureCollection = try JSONDecoder().decode(FeatureCollection.self, from: data)
            print("Decoded \(featureCollection.features.count) drone features")
            for drone in featureCollection.features.prefix(5) {
                print("MAC: \(drone.properties.mac) coords: \(drone.geometry.coordinates)")
            }
            await MainActor.run { self.drones = featureCollection.features }
        } catch {
            print("Drone fetch error:")
            print(error)
            if let decodingError = error as? DecodingError {
                print(decodingError)
            }
        }
    }
}

class TrackFetcher: ObservableObject {
    @Published var points: [TrackPoint] = []

    func fetch(mac: String) async {
        let encodedMac = mac.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? mac
        guard let url = URL(string: "https://droneaware.io/api/rid/track/\(encodedMac)") else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let response = try JSONDecoder().decode(TrackResponse.self, from: data)
            await MainActor.run {
                self.points = response.points
            }
        } catch {
            print("Track fetch error: \(error)")
        }
    }
}

class NodeFetcher: ObservableObject {
    @Published var nodes: [Node] = []
    private let url = "https://droneaware.io/api/nodes/status"
    func fetch() async {
        guard let url = URL(string: url) else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let nodeResponse = try JSONDecoder().decode(NodeResponse.self, from: data)
            await MainActor.run { self.nodes = nodeResponse.nodes }
        } catch {
            print("Node fetch error: \(error)")
        }
    }
}

class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    @Published var location: CLLocationCoordinate2D?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        authorizationStatus = manager.authorizationStatus
    }

    func requestLocation() {
        print("Location permission status: \(manager.authorizationStatus.rawValue)")

        switch manager.authorizationStatus {
        case .notDetermined:
            print("Requesting location permission")
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            print("Starting GPS update")
            manager.startUpdatingLocation()
            manager.requestLocation()
        case .denied:
            print("Location permission denied. Enable it in Settings.")
        case .restricted:
            print("Location permission restricted")
        @unknown default:
            print("Unknown location permission state")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        print("Authorization changed: \(manager.authorizationStatus.rawValue)")

        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
            manager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        print("GPS LOCATION: \(latest.coordinate.latitude), \(latest.coordinate.longitude)")
        DispatchQueue.main.async {
            self.location = latest.coordinate
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("Location error: \(error.localizedDescription)")
    }
}

// MARK: - ContentView
struct ContentView: View {
    @StateObject private var droneFetcher = DroneFetcher()
    @StateObject private var nodeFetcher = NodeFetcher()
    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 39.5, longitude: -98.35), // center US
        span: MKCoordinateSpan(latitudeDelta: 25, longitudeDelta: 40)
    )
    @State private var selectedFeature: Feature?
    @State private var showDetails = false
    @State private var panelExpanded = false
    @StateObject private var trackFetcher = TrackFetcher()
    @StateObject private var locationManager = LocationManager()
    @State private var showDrones = true
    @State private var showNodes = true
    enum DroneAgeFilter: String, CaseIterable {
        case all = "All"
        case fresh = "< 2 min"
        case recent = "2-10 min"
        case old = "> 10 min"
    }
    @State private var droneAgeFilter: DroneAgeFilter = .all
    @State private var mapPosition = MapCameraPosition.region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 39.5, longitude: -98.35),
        span: MKCoordinateSpan(latitudeDelta: 25, longitudeDelta: 40)
    ))
    @State private var trackingMode: MapUserTrackingMode = .follow
    
    var displayableNodes: [Node] {
        nodeFetcher.nodes.filter { $0.lat != nil && $0.lon != nil }
    }

    var filteredDrones: [Feature] {
        switch droneAgeFilter {
        case .all:
            return droneFetcher.drones
        case .fresh:
            return droneFetcher.drones.filter { droneAge($0.properties.timestamp) < 120 }
        case .recent:
            return droneFetcher.drones.filter {
                let age = droneAge($0.properties.timestamp)
                return age >= 120 && age < 600
            }
        case .old:
            return droneFetcher.drones.filter { droneAge($0.properties.timestamp) >= 600 }
        }
    }

    func droneAge(_ timestamp: Double?) -> Double {
        guard let timestamp else { return .greatestFiniteMagnitude }

        // DroneAware timestamps are Unix seconds but may be in the future relative
        // to the device clock. Compare using absolute difference so filtering works.
        return abs(Date().timeIntervalSince1970 - timestamp)
    }

    var mapFeatures: [Feature] {
        var features: [Feature] = []

        if showDrones {
            features.append(contentsOf: filteredDrones)
        }

        if showNodes {
            features.append(contentsOf: displayableNodes.map { node in
                Feature(
                    geometry: Geometry(type: "Point", coordinates: [node.lon!, node.lat!]),
                    properties: DroneProperties(
                        mac: "NODE::\(node.name ?? node.id)",
                        node_id: node.id,
                        ua_type: "Node",
                        faa_make: nil,
                        faa_model: nil,
                        serial_number: nil,
                        drone_category: "Node",
                        alt_geo: nil,
                        ground_speed: nil,
                        heading: nil,
                        timestamp: nil,
                        flight_time_min: nil,
                        image_path: nil
                    )
                )
            })
        }

        return features
    }

    var flightPath: [CLLocationCoordinate2D] {
        trackFetcher.points.map {
            CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
        }
    }

    func droneColor(_ timestamp: Double?) -> Color {
        guard let timestamp else { return .gray }
        let age = abs(Date().timeIntervalSince1970 - timestamp)
        if age < 120 { return .blue }
        if age < 600 { return .orange }
        return .red
    }

    func updatedText(_ timestamp: Double?) -> String {
        guard let timestamp else { return "Last Updated: Unknown" }
        let age = abs(Date().timeIntervalSince1970 - timestamp)
        if age < 60 {
            return "Updated: \(Int(age)) sec ago"
        }
        return "Updated: \(Int(age / 60)) min ago"
    }

    func featureIcon(_ feature: Feature) -> some View {
        let isNode = (feature.properties.ua_type ?? "") == "Node"
        let iconName = isNode ? "antenna.radiowaves.left.and.right.circle.fill" : "airplane.circle.fill"
        let iconColor: Color = isNode ? .green : droneColor(feature.properties.timestamp)

        return Image(systemName: iconName)
            .font(.title)
            .foregroundStyle(iconColor)
    }

    var body: some View {
        Map(position: $mapPosition, interactionModes: .all) {
            UserAnnotation()
            ForEach(mapFeatures) { feature in
                Annotation("", coordinate: CLLocationCoordinate2D(
                    latitude: feature.geometry.coordinates[1],
                    longitude: feature.geometry.coordinates[0]
                )) {
                    Button {
                        selectedFeature = feature
                        showDetails = true
                        panelExpanded = false
                        trackFetcher.points.removeAll()

                        if feature.properties.ua_type != "Node" {
                            Task {
                                if let mac = feature.properties.mac {
                                    await trackFetcher.fetch(mac: mac)
                                }
                                await MainActor.run {
                                    if !trackFetcher.points.isEmpty {
                                        let lats = trackFetcher.points.map { $0.lat }
                                        let lons = trackFetcher.points.map { $0.lon }
                                        let minLat = lats.min() ?? 0
                                        let maxLat = lats.max() ?? 0
                                        let minLon = lons.min() ?? 0
                                        let maxLon = lons.max() ?? 0
                                        let centerLat = (minLat + maxLat) / 2
                                        let centerLon = (minLon + maxLon) / 2
                                        let latDelta = max((maxLat - minLat) * 1.2, 0.005)
                                        let lonDelta = max((maxLon - minLon) * 1.2, 0.005)
                                        withAnimation {
                                            mapPosition = .region(MKCoordinateRegion(
                                                center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                                                span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
                                            ))
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        featureIcon(feature)
                    }
                }
            }

            if !flightPath.isEmpty {
                MapPolyline(coordinates: flightPath)
                    .stroke(.blue, lineWidth: 4)
            }

            if let first = trackFetcher.points.first {
                Annotation("Takeoff", coordinate: CLLocationCoordinate2D(latitude: first.lat, longitude: first.lon)) {
                    Image(systemName: "house.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.red)
                }
            }
        }
        .onTapGesture {
            withAnimation {
                showDetails = false
                selectedFeature = nil
                panelExpanded = false
                trackFetcher.points.removeAll()
            }
        }
        .task {
            print("Starting app location request")
            locationManager.requestLocation()
            await droneFetcher.fetch()
            await nodeFetcher.fetch()
        }
        .safeAreaInset(edge: .top) {
            ZStack(alignment: .topTrailing) {
                HStack {
                    Spacer()
                    Menu {
                        Toggle("Drones", isOn: $showDrones)
                        Toggle("Nodes", isOn: $showNodes)
                        Picker("Drone Age", selection: $droneAgeFilter) {
                            ForEach(DroneAgeFilter.allCases, id: \.self) { filter in
                                Text(filter.rawValue).tag(filter)
                            }
                        }
                    } label: {
                        Image(systemName: "square.3.layers.3d.top.filled")
                            .font(.title2)
                            .padding(10)
                            .background(.regularMaterial)
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal)
                .padding(.top, 10)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button {
                    print("Location button pressed")
                    locationManager.requestLocation()
                    if let location = locationManager.location {
                        print("Centering map on user: \(location.latitude), \(location.longitude)")
                        withAnimation {
                            mapPosition = .region(MKCoordinateRegion(
                                center: location,
                                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
                            ))
                        }
                    } else {
                        print("No location available yet. Waiting for GPS update...")
                        locationManager.requestLocation()
                    }
                } label: {
                    Image(systemName: "location.fill")
                        .font(.title2)
                        .padding()
                        .background(.regularMaterial)
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 20)
        }
        .overlay(alignment: .bottom) {
            if showDetails, let feature = selectedFeature {
                let isNode = feature.properties.ua_type == "Node"
                let node: Node? = {
                    guard isNode else { return nil }
                    let mac = feature.properties.mac ?? ""
                    return nodeFetcher.nodes.first { candidate in
                        let byName = "NODE::\(candidate.name ?? candidate.id)"
                        let byId = "NODE::\(candidate.id)"
                        return mac == byName || mac == byId
                    }
                }()
                VStack(spacing: 0) {
                    Capsule()
                        .frame(width: 40, height: 5)
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                    // Compact Card Content
                    HStack(alignment: .center, spacing: 12) {
                        if !isNode,
                           let path = feature.properties.image_path,
                           let url = URL(string: "https://droneaware.io\(path)") {
                            AsyncImage(url: url) { image in
                                image
                                    .resizable()
                                    .scaledToFill()
                            } placeholder: {
                                ProgressView()
                            }
                            .frame(width: 55, height: 55)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            // Title line
                            if isNode, let node = node {
                                Text(node.name ?? node.id)
                                    .font(.headline)
                            } else {
                                Text(feature.properties.faa_make ?? "Unknown Manufacturer")
                                    .font(.headline)
                            }
                            // Subtitle line
                            if isNode, let node = node {
                                Text("Node ID: \(node.id)")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                Text(feature.properties.faa_model ?? feature.properties.ua_type ?? "Unknown Model")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                            // Key stats row
                            HStack(spacing: 18) {
                                if isNode, let node = node {
                                    // Only show: Status, BLE, WiFi in compact state
                                    Label(node.online == true ? "Online" : "Offline", systemImage: node.online == true ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundColor(node.online == true ? .green : .red)
                                    Label("BLE", systemImage: node.ble_ok == true ? "dot.radiowaves.left.right" : "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundColor(node.ble_ok == true ? .blue : .orange)
                                    Label("WiFi", systemImage: node.wifi_ok == true ? "wifi" : "wifi.slash")
                                        .font(.caption)
                                        .foregroundColor(node.wifi_ok == true ? .blue : .gray)
                                } else {
                                    // Only show: altitude, speed, heading in compact state
                                    if let alt = feature.properties.alt_geo {
                                        HStack(spacing: 2) {
                                            Image(systemName: "arrow.up.and.down")
                                            Text(String(format: "%.0f m", alt))
                                        }
                                        .font(.caption)
                                    }
                                    if let spd = feature.properties.ground_speed {
                                        HStack(spacing: 2) {
                                            Image(systemName: "speedometer")
                                            Text(String(format: "%.1f m/s", spd))
                                        }
                                        .font(.caption)
                                    }
                                    if let heading = feature.properties.heading {
                                        HStack(spacing: 2) {
                                            Image(systemName: "location.north.line.fill")
                                            Text(String(format: "%.0f°", heading))
                                        }
                                        .font(.caption)
                                    }
                                }
                            }
                            // Updated time for drones
                            if !isNode {
                                Text(updatedText(feature.properties.timestamp))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .padding(.top, 2)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)

                    // Expanded details
                    if panelExpanded {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if isNode, let node = node {
                                    Text("Node ID: \(node.id)")
                                    Text("Status: \(node.online == true ? "Online" : "Offline")")
                                    Text("Last Seen: \(node.last_seen ?? "Unknown")")
                                    Text("Firmware: \(node.fw_version ?? "Unknown")")
                                    Text("CPU Temperature: \(node.cpu_temp_c.map { String(format: "%.1f°C", $0) } ?? "Unknown")")
                                    Text("BLE: \(node.ble_ok == true ? "OK" : "Offline")")
                                    Text("WiFi: \(node.wifi_ok == true ? "OK" : "Offline")")
                                    Text("Location: \(node.lat ?? 0), \(node.lon ?? 0)")
                                } else {
                                    // Image for drone only in expanded state
                                    if let path = feature.properties.image_path,
                                       let url = URL(string: "https://droneaware.io\(path)") {
                                        AsyncImage(url: url) { image in
                                            image.resizable().scaledToFill()
                                        } placeholder: {
                                            ProgressView()
                                        }
                                        .frame(width: 60, height: 60)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    }
                                    Text("MAC: \(feature.properties.mac ?? "Unknown")")
                                    Text("Node: \(feature.properties.node_id ?? "Unknown")")
                                    Text("Serial: \(feature.properties.serial_number ?? "Unknown")")
                                    Text("Category: \(feature.properties.drone_category ?? "Unknown")")
                                    Text("Flight Time: \(feature.properties.flight_time_min.map { String(format: "%.0f min", $0) } ?? "N/A")")
                                    Text("Track Points: \(trackFetcher.points.count)")
                                    if let first = trackFetcher.points.first {
                                        Text("Takeoff: \(first.lat), \(first.lon)")
                                    }
                                    Text(updatedText(feature.properties.timestamp))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                        }
                    }
                }
                .frame(height: panelExpanded ? 420 : 95)
                .background(.regularMaterial)
                .cornerRadius(25)
                .shadow(radius: 12)
                .padding()
                .gesture(
                    DragGesture()
                        .onEnded { value in
                            if value.translation.height < -50 {
                                withAnimation { panelExpanded = true }
                            }
                            if value.translation.height > 50 {
                                withAnimation { panelExpanded = false }
                            }
                        }
                )
                .onTapGesture {
                    withAnimation { panelExpanded = true }
                }
            }
        }
    }
}


#Preview {
    ContentView()
}
