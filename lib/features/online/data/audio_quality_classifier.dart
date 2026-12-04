/// Dimension 1: Structural validity of the audio container.
enum ContainerValidity { validFlac, invalidFlac, unknown }

/// Dimension 2: Full-stream audio integrity verification state.
enum AudioIntegrity { fullStreamVerified, integrityFailed, notVerified }

/// Dimension 4: Trustworthiness of the audio source's provenance.
/// Provenance is strictly independent of technical container/frame decoding.
enum SourceProvenance {
  serverReportedOriginal('server_reported_original'),
  sourceReportedLossless('source_reported_lossless'),
  unknown('unknown'),
  transcoded('transcoded'),
  userSupplied('user_supplied');

  const SourceProvenance(this.storageValue);

  final String storageValue;

  static SourceProvenance fromStorage(String? value) {
    switch (value) {
      case 'server_reported_original':
      case 'verified_original':
        return SourceProvenance.serverReportedOriginal;
      case 'source_reported_lossless':
      case 'flac_header_detected':
        return SourceProvenance.sourceReportedLossless;
      case 'transcoded':
      case 'lossy':
        return SourceProvenance.transcoded;
      case 'user_supplied':
        return SourceProvenance.userSupplied;
      default:
        return SourceProvenance.unknown;
    }
  }

  bool get isTrustworthyLossless =>
      this == SourceProvenance.serverReportedOriginal ||
      this == SourceProvenance.sourceReportedLossless;
}

/// Dimension 5: Honest user-facing quality classification.
enum QualityClassification {
  hiRes('Hi-Res'),
  lossless('Lossless'),
  flacUnverifiedSource('FLAC · Unverified source'),
  flacNotFullyVerified('FLAC · Not fully verified'),
  invalidAudio('Invalid audio'),
  lossy('Lossy');

  const QualityClassification(this.label);

  final String label;
}

/// Complete evidence-based quality assessment combining technical audio
/// properties and independent source provenance.
class AudioQualityAssessment {
  const AudioQualityAssessment({
    required this.containerValidity,
    required this.audioIntegrity,
    required this.provenance,
    required this.classification,
    this.sampleRate,
    this.bitDepth,
    this.channels,
    this.duration,
    this.isLossyFormat = false,
  });

  final ContainerValidity containerValidity;
  final AudioIntegrity audioIntegrity;
  final SourceProvenance provenance;
  final QualityClassification classification;
  final int? sampleRate;
  final int? bitDepth;
  final int? channels;
  final Duration? duration;
  final bool isLossyFormat;

  /// Hi-Res threshold: sample rate > 48 kHz OR bit depth > 16 bits.
  /// Technical properties alone never grant Hi-Res classification without
  /// verified integrity and trustworthy lossless provenance.
  bool get hasHiResProperties =>
      (sampleRate != null && sampleRate! > 48000) ||
      (bitDepth != null && bitDepth! > 16);
}

/// Classifies audio quality strictly from verified technical evidence and
/// independent source provenance.
class AudioQualityClassifier {
  const AudioQualityClassifier._();

  static AudioIntegrity integrityFromStorage(String? verificationStatus) {
    switch (verificationStatus) {
      case 'verified':
      case 'passed':
        return AudioIntegrity.fullStreamVerified;
      case 'invalid_container':
      case 'invalid_streaminfo':
      case 'frame_integrity_failed':
      case 'truncated':
      case 'failed':
        return AudioIntegrity.integrityFailed;
      default:
        return AudioIntegrity.notVerified;
    }
  }

  static AudioQualityAssessment classify({
    required ContainerValidity containerValidity,
    required AudioIntegrity audioIntegrity,
    required SourceProvenance provenance,
    int? sampleRate,
    int? bitDepth,
    int? channels,
    Duration? duration,
    bool isLossyFormat = false,
  }) {
    final QualityClassification classification;

    if (isLossyFormat || provenance == SourceProvenance.transcoded) {
      classification = QualityClassification.lossy;
    } else if (containerValidity == ContainerValidity.invalidFlac ||
        audioIntegrity == AudioIntegrity.integrityFailed ||
        (sampleRate != null && sampleRate <= 0)) {
      classification = QualityClassification.invalidAudio;
    } else if (containerValidity == ContainerValidity.validFlac &&
        audioIntegrity == AudioIntegrity.fullStreamVerified) {
      if (provenance.isTrustworthyLossless) {
        final isHiRes =
            (sampleRate != null && sampleRate > 48000) ||
            (bitDepth != null && bitDepth > 16);
        classification = isHiRes
            ? QualityClassification.hiRes
            : QualityClassification.lossless;
      } else {
        // Valid FLAC with full-stream decode, but provenance is unknown or
        // user-supplied: never claim genuine original lossless.
        classification = QualityClassification.flacUnverifiedSource;
      }
    } else {
      // Valid FLAC container (or unknown container with FLAC extension) whose
      // full-stream frame integrity has not been verified.
      classification = QualityClassification.flacNotFullyVerified;
    }

    return AudioQualityAssessment(
      containerValidity: containerValidity,
      audioIntegrity: audioIntegrity,
      provenance: provenance,
      classification: classification,
      sampleRate: sampleRate,
      bitDepth: bitDepth,
      channels: channels,
      duration: duration,
      isLossyFormat: isLossyFormat,
    );
  }
}
