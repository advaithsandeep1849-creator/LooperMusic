import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/features/online/data/download_job_store.dart';
import 'package:metadata_god/metadata_god.dart';

const String flacPocChannelName = 'com.looper.music/flac_poc';

/// Headless Dart entrypoint invoked by Android `FlacPocWorker` (Stage 5D.2a POC).
///
/// Proves that Isar and MetadataGod initialize cleanly without an Activity and
/// can read an existing [DownloadJob] record safely.
@pragma('vm:entry-point')
Future<void> flacBackgroundPocMain() async {
  WidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(flacPocChannelName);
  channel.setMethodCallHandler((call) async {
    if (call.method != 'runPoc') {
      throw MissingPluginException('Unknown POC method: ${call.method}');
    }

    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
    final jobId = args['jobId'] as String?;

    final hadExistingIsar = Isar.getInstance() != null;
    await DbService.init();

    var metadataGodOk = false;
    String? metadataGodError;
    try {
      await MetadataGod.initialize();
      metadataGodOk = true;
    } catch (e) {
      metadataGodError = e.toString();
    }

    DownloadJob? job;
    if (jobId != null && jobId.isNotEmpty) {
      job = await IsarDownloadJobStore(DbService.isar).getByJobId(jobId);
    }

    return <String, dynamic>{
      'ok': true,
      'isarInitialized': Isar.getInstance() != null,
      'reusedExistingIsar': hadExistingIsar,
      'metadataGodInitialized': metadataGodOk,
      'metadataGodError': metadataGodError,
      'jobFound': job != null,
      'jobStatus': job?.status,
      'jobEpoch': job?.epoch,
    };
  });
}
