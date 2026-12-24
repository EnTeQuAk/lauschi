/// Data models for ARD Sounds API responses.
///
/// Maps to GraphQL schema types: ProgramSet, Item, and nested
/// audio/image structures. Only fields relevant to lauschi are included.
library;

class ArdProgramSet {
  const ArdProgramSet({
    required this.id,
    required this.title,
    this.synopsis,
    this.numberOfElements = 0,
    this.lastItemAdded,
    this.feedUrl,
    this.imageUrl,
    this.publisher,
    this.showType,
    this.description,
    this.organizationName,
    this.brandingColor,
  });

  factory ArdProgramSet.fromJson(Map<String, dynamic> json) {
    final image = json['image'] as Map<String, dynamic>?;
    final pubService = json['publicationService'] as Map<String, dynamic>?;
    final org = pubService?['organization'] as Map<String, dynamic>?;

    return ArdProgramSet(
      id: '${json['id']}',
      title: json['title'] as String? ?? '',
      synopsis: json['synopsis'] as String?,
      numberOfElements: json['numberOfElements'] as int? ?? 0,
      lastItemAdded: parseArdDateTime(json['lastItemAdded']),
      feedUrl: json['feedUrl'] as String?,
      imageUrl: (image?['url1X1'] ?? image?['url']) as String?,
      publisher: pubService?['title'] as String?,
      showType: json['showType'] as String?,
      description: json['description'] as String?,
      organizationName: org?['name'] as String?,
      brandingColor: pubService?['brandingColor'] as String?,
    );
  }

  final String id;
  final String title;
  final String? synopsis;
  final int numberOfElements;
  final DateTime? lastItemAdded;
  final String? feedUrl;
  final String? imageUrl;
  final String? publisher;

  /// ARD show type: INFINITE_SERIES, FINITE_SERIES, SEASON_SERIES, SINGLE.
  final String? showType;

  /// The show runs on with standalone stories (Betthupferl, Kakadu), so a
  /// kid starts with its latest. A finished series plays from its start.
  bool get playsLatestFirst => showType == infiniteSeries;

  /// ARD's [showType] for a show that runs on.
  static const infiniteSeries = 'INFINITE_SERIES';

  /// HTML description, richer than synopsis. May contain age ranges.
  final String? description;

  /// Short broadcaster name (e.g., "BR", "WDR", "NDR").
  final String? organizationName;

  /// Publisher hex brand color (e.g., "#FF6B00").
  final String? brandingColor;
}

/// Multipart group metadata from the ARD Sounds Grouping type.
class ArdGroup {
  const ArdGroup({required this.title, this.type, this.count});

  factory ArdGroup.fromJson(Map<String, dynamic> json) {
    return ArdGroup(
      title: json['title'] as String? ?? '',
      type: json['type'] as String?,
      count: json['count'] as int?,
    );
  }

  /// Group title (e.g., "Superhelden :").
  final String title;

  /// Group type: "MULTIPART", "SEASON", or "SERIES".
  final String? type;

  /// Number of episodes in this group.
  final int? count;

  /// Cleaned display title (strips trailing colons/whitespace).
  String get displayTitle => title.replaceFirst(RegExp(r'\s*:\s*$'), '').trim();
}

class ArdItem {
  const ArdItem({
    required this.id,
    required this.title,
    required this.publishDate,
    this.titleClean,
    this.synopsis,
    this.duration = 0,
    this.partNumber,
    this.isPublished = true,
    this.endDate,
    this.imageUrl,
    this.programSetId,
    this.programSetTitle,
    this.audios = const [],
    this.groupId,
    this.group,
  });

  factory ArdItem.fromJson(Map<String, dynamic> json) {
    final image = json['image'] as Map<String, dynamic>?;
    final programSet = json['programSet'] as Map<String, dynamic>?;
    final groupJson = json['group'] as Map<String, dynamic>?;

    final audioList = json['audios'] as List<dynamic>? ?? [];
    final audios =
        audioList
            .whereType<Map<String, dynamic>>()
            .map(ArdAudio.fromJson)
            .toList();

    return ArdItem(
      id: '${json['id']}',
      title: json['title'] as String? ?? '',
      titleClean: json['titleClean'] as String?,
      synopsis: json['synopsis'] as String?,
      duration: json['duration'] as int? ?? 0,
      publishDate: parseArdDateTime(json['publishDate']) ?? DateTime.now(),
      // ARD calls it episodeNumber, but it counts the parts of a
      // multi-part story, not the episodes of a show.
      partNumber: json['episodeNumber'] as int?,
      isPublished: json['isPublished'] as bool? ?? true,
      endDate: parseArdDateTime(json['endDate']),
      imageUrl: (image?['url1X1'] ?? image?['url']) as String?,
      programSetId: programSet?['id'] as String?,
      programSetTitle: programSet?['title'] as String?,
      audios: audios,
      groupId: json['groupId'] as String?,
      group: groupJson != null ? ArdGroup.fromJson(groupJson) : null,
    );
  }

  final String id;
  final String title;

  /// Title with suffixes stripped (age/broadcaster/genre info removed).
  /// Falls back to [title] when null.
  final String? titleClean;
  final String? synopsis;

  /// Duration in seconds.
  final int duration;
  final DateTime publishDate;

  /// The part within a multi-part story ([group]), not a number across
  /// the show.
  final int? partNumber;
  final bool isPublished;

  /// When this content expires. Null means permanent or unspecified.
  final DateTime? endDate;
  final String? imageUrl;

  /// The show this episode belongs to.
  final String? programSetId;
  final String? programSetTitle;
  final List<ArdAudio> audios;

  /// Multipart group ID, if this episode belongs to a story arc.
  final String? groupId;

  /// Group metadata (title, type, count) when available.
  final ArdGroup? group;

  /// Clean display title, stripping suffixes like age recommendations.
  String get displayTitle => titleClean ?? title;

  /// Duration in milliseconds (for lauschi's internal format).
  int get durationMs => duration * 1000;

  /// Best audio URL: prefer MP3 for widest compat, fallback to any.
  String? get bestAudioUrl {
    final mp3 = audios.where((a) => a.mimeType.contains('mp3')).toList();
    if (mp3.isNotEmpty) return mp3.first.url;
    return audios.isNotEmpty ? audios.first.url : null;
  }

  /// Provider URI for this item in lauschi's format.
  String get providerUri => 'ard:item:$id';
}

/// Audio asset from ARD Sounds (AssetType in the GraphQL schema).
class ArdAudio {
  const ArdAudio({required this.url, required this.mimeType});

  factory ArdAudio.fromJson(Map<String, dynamic> json) {
    return ArdAudio(
      url: json['url'] as String? ?? '',
      mimeType: json['mimeType'] as String? ?? 'audio/mp3',
    );
  }

  final String url;

  /// MIME type, e.g. 'audio/mp3', 'audio/mp4'.
  final String mimeType;
}

/// Paginated result of ArdItem queries.
class ArdItemPage {
  const ArdItemPage({
    required this.items,
    this.hasNextPage = false,
    this.endCursor,
    this.totalCount = 0,
  });

  final List<ArdItem> items;
  final bool hasNextPage;
  final String? endCursor;
  final int totalCount;
}

/// A date from the ARD Sounds API, or null when it's missing or malformed.
DateTime? parseArdDateTime(Object? value) {
  if (value == null) return null;
  if (value is String) return DateTime.tryParse(value);
  return null;
}
