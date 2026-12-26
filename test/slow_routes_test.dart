// How long each call waits for its answer. Most give up after requestTimeout.
// Some the API answers only once something slow is done, within a bound of its
// own, and a client that gives up before reports as failed what the API then
// does.
//
// The limits are the desktop app's (`requestLimits`, `uploadLimits` and each
// call's `answerMs` in desktop-electrobun/src/mainview/src/lib/api/).
import 'dart:async';
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:duvet_client/duvet.dart';
import 'package:duvet_client/http/router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// A call the API answers slowly: the most the API takes (null: as long as the
/// files are many), and how long the call waits.
typedef _Slow = (Future<void> Function(RestClient), Duration?, Duration);

const _s = Duration(seconds: 1);
const _minute = Duration(minutes: 1);
const _day = Duration(days: 1);

const _bucket = BucketPayload(
    name: 'b',
    endpoint: 'https://s3.example',
    bucketName: 'b',
    accessKeyId: 'k',
    secretAccessKey: 's');
const _move = CreateTransferPayload(source: 'b1', target: 'b2');

final _slow = <String, _Slow>{
  // An email: 10 s to connect, 30 s to hand it over (internal/adapters/mailer).
  'signIn': (
    (c) => c.signIn(username: 'u', password: 'p', email: 'e@x.y'),
    _s * 40,
    _minute
  ),
  'sendVerificationEmail': ((c) => c.sendVerificationEmail(), _s * 40, _minute),
  'forgotPassword': ((c) => c.forgotPassword('e@x.y'), _s * 40, _minute),
  'sendResetPasswordEmail': (
    (c) => c.sendResetPasswordEmail(),
    _s * 40,
    _minute
  ),
  'sendChangeEmail': ((c) => c.sendChangeEmail('e@x.y'), _s * 40, _minute),
  // A bucket checked, or a transfer's probed (transferCallTimeout).
  'createMyBucket': ((c) => c.createMyBucket(_bucket), _s * 30, _minute),
  'updateMyBucket': ((c) => c.updateMyBucket('b1', _bucket), _s * 30, _minute),
  'createSpaceBucket': (
    (c) => c.createSpaceBucket('s1', _bucket),
    _s * 30,
    _minute
  ),
  'updateSpaceBucket': (
    (c) => c.updateSpaceBucket('s1', 'b1', _bucket),
    _s * 30,
    _minute
  ),
  'createMyTransfer': ((c) => c.createMyTransfer(_move), _s * 30, _minute),
  'createSpaceTransfer': (
    (c) => c.createSpaceTransfer('s1', _move),
    _s * 30,
    _minute
  ),
  // A file deleted from its storage (transferCallTimeout), or all of them.
  'deleteMyAttachment': ((c) => c.deleteMyAttachment('a1'), _s * 30, _minute),
  'deleteSpaceAttachment': (
    (c) => c.deleteSpaceAttachment('s1', 'a1'),
    _s * 30,
    _minute
  ),
  'deleteAllMyAttachments': ((c) => c.deleteAllMyAttachments(), null, _day),
  'deleteAllSpaceAttachments': (
    (c) => c.deleteAllSpaceAttachments('s1'),
    null,
    _day
  ),
  'deleteMyBucket': (
    (c) => c.deleteMyBucket('b1', deleteFiles: true),
    null,
    _day
  ),
  'deleteSpaceBucket': (
    (c) => c.deleteSpaceBucket('s1', 'b1', deleteFiles: true),
    null,
    _day
  ),
  // The deletion's transaction (accountDeletionTime).
  'deleteAccount': ((c) => c.deleteAccount('p'), _s * 120, _s * 150),
  // A file read from its storage: 30 s without a byte (smallFileTimeout,
  // streamIdleTimeout), and the turns it waits for, 2 s each.
  'signedFile': (
    (c) => E2eApi(c).signedFile('/attachments/a1?sig=s'),
    _s * 36,
    _minute
  ),
};

/// Every other call, by its file: the API answers it at once, or within
/// [defaultRequestTimeout] (a message search's two queries, 5 s each). A
/// message sent again while its first try is still being posted may wait 30 s
/// for it: the desktop gives up on it after 20 s too, and its nonce makes one
/// more try safe. What a call sends as a form or as bytes waits as an upload
/// does, whatever the call.
const _quick = {
  'methods': '''
    acceptFriendRequest acceptTeamInvite ackConversation ackRoom
    activateMyBucket activateSpaceBucket addBotToSpace addConversationReaction
    addFavourite addRoomReaction assignRoleToMember banUser cancelMyTransfer
    cancelSpaceTransfer changeEmail clearNotificationLevel createApplication
    createBot createCommand createDM createEmoji createGroup createRole
    createRoom createRoomInvite createSpace createSticker createTeam
    createWebhook deactivateMyBucket deactivateSpaceBucket declineTeamInvite
    deleteApplication deleteBot deleteCommand deleteDirectMessage deleteEmoji
    deleteMessage deletePushRegistration deleteRole deleteRoom
    deleteRoomOverwrite deleteSpace deleteSticker deleteTeam deleteWebhook
    fetchDefaultSticker forwardMessage getBotUser getCallHistory getCommand
    getConversationMessageThread getConversationPins getConversations
    getDirectMessageById getDirectMessages getDirectMessagesAfter getFavourites
    getFriends getInvite getMentionCounts getMessageById getMessages
    getMessagesAfter getMessageThread getMyAttachments getMyBuckets
    getMyStorageStatus getMyTransfer getMyTransferFiles getMyTransfers
    getNotificationSettings getPendingRequests getRoomPins getSentRequests
    getSpaceAttachments getSpaceBans getSpaceBuckets getSpaceCommands
    getSpaceMembers getSpaceStorageUsed getSpaceTransfer getSpaceTransferFiles
    getSpaceTransfers inviteToTeam joinInvite kickMember leaveConversation
    leaveSpace listApplications listCommands listDefaultStickers listEmojis
    listMyEmojis listMyStickers listMyTeamInvites listSpaceInvites listStickers
    listTeamMembers listTeams listWebhooks me overwriteCommands
    pinConversationMessage pinRoomMessage rejectFriendRequest removeBotFromSpace
    removeConversationReaction removeFavourite removeRoleFromMember
    removeRoomReaction removeTeamMember renewSession resetBotToken resetPassword
    resetWebhookToken resignAttachment revokeInvite searchConversationMessages
    searchSpaceMessages sendCommandInteraction sendComponentInteraction
    sendConversationRecording sendConversationTyping sendFriendRequest
    sendMessage sendRecordingIndicator sendTypingIndicator sendVoiceNote
    setMemberVoice setNotificationLevel setPushRegistration setStatus
    submitModal transferSpaceOwnership transferTeamOwnership unbanUser unfriend
    unpinConversationMessage unpinRoomMessage updateApplication updateBot
    updateCommand updateConversation updateEmoji updateMessage updateRole
    updateRoom updateSpace updateSticker updateTeam updateUser
    updateUserFlagsBadges updateWebhook uploadProfileImage upsertRoomOverwrite
    useCommand useComponent verifyEmail''',
  'rest': '''
    logIn logout refreshSession renewSession''',
  'e2e': '''
    ackShare addMember bindDevice claimKeyPackages clearInbox commit
    completeShare config decryptFailures deleteDevice deletedMessages
    deleteMessage deviceChallenge devices editMessage groupInfo identities
    identity identityBackup inbox leave putDeviceList putIdentity
    putKeyPackages putSegment putShare putSharePart queue registerDevice
    removeMember reportDecryptFailure segment segments sendMessage
    sendToDevice sharePart shares''',
};

/// How long [call] waits before the last of its body went, and once it did.
Future<({Set<Duration> sending, Duration answer})> _limitsOf(
    Future<void> Function(RestClient) call,
    {Duration requestTimeout = defaultRequestTimeout}) async {
  final armed = <Duration>[];
  late List<Duration> untilAnswer;
  final api = RestClient(
      // Its handler runs once it has the whole body.
      MockClient((_) async {
    untilAnswer = [...armed];
    return http.Response('no', 500);
  }), token: 'tok', requestTimeout: requestTimeout);
  await runZoned(
      () => expectLater(call(api), throwsA(isA<DuvetApiException>())),
      zoneSpecification:
          ZoneSpecification(createTimer: (self, parent, zone, duration, f) {
    armed.add(duration);
    return parent.createTimer(zone, duration, f);
  }));
  return (
    sending: {...untilAnswer.take(untilAnswer.length - 1)},
    answer: untilAnswer.last
  );
}

/// The public calls of lib/http/[file].dart, each with its source.
Map<String, String> _callsIn(String file) {
  final source =
      File('lib/http/$file.dart').readAsStringSync().replaceAll('\r\n', '\n');
  final heads = RegExp(r'^  Future<[^\n]*?>\s+(\w+)\(', multiLine: true)
      .allMatches(source)
      .toList();
  return {
    for (final (i, head) in heads.indexed)
      if (!head[1]!.startsWith('_'))
        head[1]!: source.substring(head.start,
            i + 1 < heads.length ? heads[i + 1].start : source.length),
  };
}

void main() {
  group('a call the API answers slowly outwaits it:', () {
    for (final MapEntry(key: name, value: (call, api, limit))
        in _slow.entries) {
      test('$name waits ${limit.inSeconds} s', () async {
        expect((await _limitsOf(call)).answer, limit);
        if (api != null) expect(limit, greaterThan(api));
      });
    }

    test('but for a client that waits longer for everything', () async {
      const long = Duration(minutes: 5);
      for (final (call, _, limit) in _slow.values) {
        final waits = await _limitsOf(call, requestTimeout: long);
        expect(waits.answer, limit > long ? limit : long);
      }
    });
  });

  test('every call says how long it waits', () {
    for (final MapEntry(key: file, value: quick) in _quick.entries) {
      final listed = {...quick.trim().split(RegExp(r'\s+'))};
      final calls = _callsIn(file)..remove('request');
      expect(
          calls.keys.where((c) => !listed.contains(c) && !_slow.containsKey(c)),
          isEmpty,
          reason: 'new in lib/http/$file.dart: if the API does something slow '
              'before it answers (a storage called, an email sent, a wait), '
              'give the call a timeout and a line in _slow; else list it in '
              '_quick');
      expect(listed.where((c) => !calls.containsKey(c)), isEmpty,
          reason: 'in _quick, and gone from lib/http/$file.dart');
      expect(
          calls.entries
              .where((c) => listed.contains(c.key))
              .where((c) => c.value.contains('timeout: _patient('))
              .map((c) => c.key),
          isEmpty,
          reason: 'waits longer, so it belongs in _slow');
    }
  });

  test('any other call keeps requestTimeout', () async {
    for (final call in <Future<void> Function(RestClient)>[
      (c) => c.getFriends(),
      (c) => c.sendMessage('r1', 'hi'),
      (c) => c.updateUser(alias: 'a'),
      // Without its files, a bucket's deletion calls no storage.
      (c) => c.deleteMyBucket('b1'),
      (c) => c.deleteSpaceBucket('s1', 'b1'),
      (c) => E2eApi(c).config(),
    ]) {
      expect((await _limitsOf(call)).answer, defaultRequestTimeout);
      expect((await _limitsOf(call, requestTimeout: _s * 3)).answer, _s * 3);
    }
  });

  // The API stores a request's files once it has the whole body, one after
  // another: 30 s and 1 s more per 256 KiB each (copyTimeout), and 30 s to
  // record it (uploadCommitTimeout).
  group('an upload, once its body went, waits for its files to be stored:', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('duvet_test'));
    tearDown(() => dir.deleteSync(recursive: true));
    File file(String name, int size) =>
        File('${dir.path}/$name')..writeAsBytesSync(Uint8List(size));
    const mib = 1024 * 1024;

    for (final (name, call, files, seconds)
        in <(String, Future<void> Function(RestClient), List<int>, int)>[
      (
        'a message with a file',
        (c) => c.sendMessage('r1', 'hi', files: [file('a.txt', 10)]),
        [10],
        62
      ),
      (
        'a message with two',
        (c) => c.sendMessage('r1', 'hi',
            files: [file('a.bin', mib), file('b.bin', 2 * mib)]),
        [mib, 2 * mib],
        // The form's own lines pass 3 MiB.
        120 + 2 * 13
      ),
      ('a voice note', (c) => c.sendVoiceNote('r1', Uint8List(10)), [10], 62),
      (
        'a profile picture',
        (c) => c.uploadProfileImage(
            ProfileImageKind.avatar, Uint8List(10), 'a.png'),
        [10],
        62
      ),
      // The API deletes the picture it had before it answers.
      (
        'a picture removed',
        (c) => c.updateSpace('s1', removeIcon: true),
        [],
        62
      ),
      (
        'an encrypted file',
        (c) => E2eApi(c).putSharePart('c1', 'h1', 0, Uint8List(mib)),
        [mib],
        68
      ),
    ]) {
      test('$name $seconds s', () async {
        final waits = await _limitsOf(call);
        expect(waits.answer, _s * seconds);
        // One that stalls on its way is still given up in the usual time.
        expect(waits.sending, {defaultRequestTimeout});
        final api =
            files.fold(0, (s, size) => s + 60 + (size / (256 * 1024)).ceil());
        expect(seconds, greaterThan(max(api, 30)));
      });
    }
  });

  group('cancelled while it waits for its answer, a call ends at once:', () {
    late HttpServer server;
    late RestClient api;
    late Completer<void> arrived;
    setUp(() async {
      // It takes every request whole, and answers none.
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      arrived = Completer();
      server.listen((request) async {
        await request.drain<void>();
        arrived.complete();
      });
      api = RestClient(http.Client(),
          token: 'tok',
          router: ApiRouter(api: '127.0.0.1:${server.port}', secure: false));
    });
    tearDown(() async {
      api.client.close();
      await server.close(force: true);
    });

    for (final (name, call)
        in <(String, Future<void> Function(RestClient, Future<void>))>[
      (
        'an upload',
        (c, cancel) => c.request('POST', '/api/rooms/r1/messages', 'upload',
            files: [
              (field: 'files', bytes: [1], filename: 'a.bin')
            ],
            abortTrigger: cancel)
      ),
      (
        'a download',
        (c, cancel) =>
            E2eApi(c).signedFile('/attachments/a1?sig=s', abortTrigger: cancel)
      ),
    ]) {
      test(name, () async {
        final cancel = Completer<void>();
        final ended = expectLater(call(api, cancel.future),
            throwsA(isA<http.RequestAbortedException>()));
        await arrived.future;
        final watch = Stopwatch()..start();
        cancel.complete();
        await ended;
        expect(watch.elapsed, lessThan(_s * 5));
      });
    }
  });
}
