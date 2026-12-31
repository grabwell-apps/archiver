import CLibArchive

/// Versions of the bundled libraries, shown in About › Acknowledgements and in diagnostics.
public enum EngineInfo {
    public static var libarchiveVersion: String { String(cString: archive_version_details()) }
}
