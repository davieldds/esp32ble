import Foundation

struct DescriptorCache {
    private let directory: URL?
    private static let maximumBytes = 1_048_576

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("ESP32BLE-Descriptors-v1", isDirectory: true)) {
        self.directory = directory
    }

    struct Entry {
        let revision: String
        let descriptor: Descriptor
    }

    func load(for device: UUID) throws -> Entry? {
        guard let file = file(for: device) else { return nil }
        let size: Int
        do {
            size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard (1...Self.maximumBytes).contains(size) else { throw LinkError.malformed }
        let header = try JSONDecoder().decode(DescriptorHeader.self, from: Data(contentsOf: file))
        guard header.schemaMinor == 4, header.nextCursor == nil, let revision = header.revision,
              Self.isRevision(revision), let tabs = header.tabs else { throw LinkError.malformed }
        return Entry(revision: revision, descriptor: try Descriptor(header: header, fragments: tabs))
    }

    @discardableResult
    func store(_ descriptor: Descriptor, header: DescriptorHeader, for device: UUID) throws -> Bool {
        guard let directory, let file = file(for: device), header.schemaMinor == 4,
              let revision = header.revision, Self.isRevision(revision) else { return false }

        let complete = DescriptorHeader(protocolMajor: header.protocolMajor, protocolMinor: header.protocolMinor,
                                        schemaMajor: header.schemaMajor, schemaMinor: header.schemaMinor,
                                        deviceType: header.deviceType, name: header.name, revision: revision,
                                        tabs: descriptor.tabs, nextCursor: nil)
        let data = try JSONEncoder().encode(complete)
        guard data.count <= Self.maximumBytes else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return true
    }

    func remove(for device: UUID) {
        if let file = file(for: device) { try? FileManager.default.removeItem(at: file) }
    }

    private func file(for device: UUID) -> URL? {
        directory?.appendingPathComponent(device.uuidString).appendingPathExtension("json")
    }

    private static func isRevision(_ revision: String) -> Bool {
        let bytes = revision.utf8
        // 16 bytes have 22 unpadded base64url characters and only two data bits in the last character.
        return bytes.count == 22 && revision.last.map { "AQgw".contains($0) } == true &&
            bytes.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
}
