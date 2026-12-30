import 'package:path/path.dart' as p;

/// [folder] with a trailing separator so prefix checks match only files and
/// subfolders inside it (never a sibling like "/MusicVideos"), using the host
/// platform's separator ("/" on Android/iOS/macOS/Linux, "\" on Windows).
String folderPathPrefix(String folder) =>
    folder.endsWith('/') || folder.endsWith(r'\')
    ? folder
    : '$folder${p.separator}';
