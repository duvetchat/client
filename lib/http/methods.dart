import 'dart:async';
import 'dart:io';
import 'dart:convert' show jsonEncode, jsonDecode;
import 'dart:typed_data' show Uint8List;

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;
import 'package:duvet_client/http/ack.dart';
import 'package:duvet_client/http/router.dart';
import 'package:duvet_client/http/send.dart';
import 'package:duvet_client/errors.dart';
import 'package:duvet_client/models/types.dart';

// A voice note goes as the file voice-note.<format>, with the media type of its
// format: WebM/Opus as the desktop app records it, Ogg/Opus, or AAC in MP4.
const _voiceNote = 'voice-note';
const _voiceNoteTypes = {
  'webm': 'audio/webm',
  'ogg': 'audio/ogg',
  'm4a': 'audio/mp4',
};

// The waits longer than [slowAnswer], for answers the API gives only once
// something slow is done. test/slow_routes_test.dart has every call's limit.

// Files deleted from their storages one after another, as long as their number
// takes.
const _filesDeleted = Duration(days: 1);

// An account's deletion, whose transaction the API gives 2 minutes.
const _accountDeleted = Duration(seconds: 150);

// An upload once its body went, as the desktop's `uploadLimits` have it: the
// API stores its files one after another, each for 30 s and 1 s more per
// 256 KiB at most, then 30 s to record it. A second more per 256 KiB is for
// what was still on its way as the last piece left.
Duration _uploadStored(int bytes, int files) => Duration(
    seconds: 60 * (files > 1 ? files : 1) + 2 * (bytes / (256 * 1024)).ceil());

/// How many members a page of [RestMethods.getSpaceMembers] has.
const membersPageSize = 50;

/// How long a bio ([RestMethods.updateUser]'s `bio`) may be once trimmed,
/// in characters as the API counts them: Unicode code points ([String.runes]),
/// so an emoji such as 😀 is one where [String.length] counts two.
const maxBioLength = 190;

/// How long a custom status's text ([RestMethods.updateUser]'s `statusText`)
/// may be once trimmed, in characters counted as [maxBioLength]'s are.
const maxStatusTextLength = 128;

/// How many colors a [MentionStyle] ([RestMethods.updateUser]'s
/// `mentionStyle`) has at most.
const maxMentionColors = 6;

/// A file part of a multipart request.
typedef FilePart = ({String field, List<int> bytes, String filename});

// The media types of the files the API takes, by extension: it keeps the type
// a file part declares.
const _mediaTypes = {
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'avif': 'image/avif',
  'svg': 'image/svg+xml',
  'mp4': 'video/mp4',
  'webm': 'video/webm',
  'mov': 'video/quicktime',
  'mp3': 'audio/mpeg',
  'm4a': 'audio/mp4',
  'ogg': 'audio/ogg',
  'wav': 'audio/wav',
  'flac': 'audio/flac',
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'json': 'application/json',
  'zip': 'application/zip',
};

MediaType _mediaTypeOf(String filename) {
  final dot = filename.lastIndexOf('.');
  final ext = dot < 0 ? '' : filename.substring(dot + 1).toLowerCase();
  // A voice note's WebM is audio, where any other WebM is a video.
  final voiceNote = dot >= 0 && filename.substring(0, dot) == _voiceNote
      ? _voiceNoteTypes[ext]
      : null;
  return MediaType.parse(
      voiceNote ?? _mediaTypes[ext] ?? 'application/octet-stream');
}

// A file's name without its folders: on Windows a path may separate them with
// either slash.
String _basename(String path) =>
    path.split(Platform.isWindows ? RegExp(r'[/\\]') : RegExp('/')).last;

// ---------------------------------------------------------------------------
// Api responses
// ---------------------------------------------------------------------------

mixin RestMethods {
  http.Client get client;
  ApiRouter get router;
  Map<String, String> get authHeaders;

  /// What the app is, `<platform>/<major.minor.patch>` (`android/1.1.0`),
  /// which every request sends as `X-Duvet-Client` and the gateway's identify
  /// as `client`: the API takes end-to-end encryption's routes, and a
  /// conversation's, only from a client whose version has it (a 426,
  /// [DuvetUpdateRequiredException], otherwise). None, as by default, sends
  /// neither.
  String? get duvetClient => null;

  /// Renews the session's tokens after a request got a 401, and answers
  /// whether it did: the request is then sent once more.
  Future<bool> renewSession() async => false;

  /// How long a request may go without progress before it fails with a
  /// [TimeoutException] ([defaultRequestTimeout]: connecting, sending its body
  /// and receiving the answer count as progress). A call whose answer the API
  /// gives only once a storage or an email is done waits longer for it, a
  /// minute or more, and so does an upload once its body went.
  Duration get requestTimeout => defaultRequestTimeout;

  // The time a route the API answers slowly may take, [bound], or
  // [requestTimeout] when that's longer.
  Duration _patient(Duration bound) =>
      requestTimeout > bound ? requestTimeout : bound;

  // -------------------------------------------------------------------------
  // Auth (logging in and out is [RestClient]'s, which keeps the tokens)
  // -------------------------------------------------------------------------

  /// Makes an account; it is verified by the link the API emails.
  Future<void> signIn({
    required String username,
    String? alias,
    required String password,
    required String email,
  }) async {
    await request('POST', '/api/auth/signin', 'sign in',
        json: {
          'username': username,
          'alias': alias,
          'password': password,
          'email': email,
        },
        renew: false,
        timeout: _patient(slowAnswer));
  }

  Future<void> verifyEmail(String token) async {
    await request('POST', '/api/auth/verify', 'verify email',
        json: {'token': token}, renew: false);
  }

  Future<void> sendVerificationEmail() async {
    await request('POST', '/api/auth/verify/send', 'send verification email',
        timeout: _patient(slowAnswer));
  }

  /// Sets a new password with the token its email gave, which ends every
  /// session of the user. [removeDevices] removes every device of theirs too,
  /// with what they hold for end-to-end encryption: for whoever lost them.
  Future<void> resetPassword(String token, String password,
      {bool removeDevices = false}) async {
    await request('POST', '/api/auth/reset-password', 'reset password',
        json: {
          'token': token,
          'password': password,
          if (removeDevices) 'remove_devices': true,
        },
        renew: false);
  }

  Future<void> forgotPassword(String email) async {
    await request('POST', '/api/auth/forgot-password', 'send reset email',
        json: {'email': email}, renew: false, timeout: _patient(slowAnswer));
  }

  Future<void> sendResetPasswordEmail() async {
    await request(
        'POST', '/api/auth/reset-password/send', 'send reset password email',
        timeout: _patient(slowAnswer));
  }

  Future<void> changeEmail(String token, String email) async {
    await request('POST', '/api/auth/change-email', 'change email',
        json: {'token': token, 'email': email}, renew: false);
  }

  Future<void> sendChangeEmail(String email) async {
    await request(
        'POST', '/api/auth/change-email/send', 'send email change request',
        json: {'email': email}, timeout: _patient(slowAnswer));
  }

  // -------------------------------------------------------------------------
  // Spaces
  // -------------------------------------------------------------------------

  /// Makes a space, with a text and a voice room; answers it with its rooms.
  Future<CreatedSpace> createSpace(String name, {String? description}) async {
    final response =
        await request('POST', '/api/spaces', 'create space', json: {
      'name': name,
      if (description != null && description.isNotEmpty)
        'description': description,
    });
    return CreatedSpace.fromJson(_decodeMap(response));
  }

  /// Deletes the space, which only its owner may do (anyone else gets a 403;
  /// a space already gone, a 404). Its members get SPACE_DELETE.
  Future<void> deleteSpace(String spaceId) async {
    await request('DELETE', '/api/spaces/$spaceId', 'delete space');
  }

  /// Hands the space on to [userId], one of its members who is a person,
  /// which only its owner may do (anyone else gets a 403). The owner stays a
  /// member with their roles. Its members get SPACE_UPDATE with the new owner.
  Future<GatewaySpace> transferSpaceOwnership(
      String spaceId, String userId) async {
    final response = await request(
        'PUT', '/api/spaces/$spaceId/owner', 'transfer space ownership',
        json: {'user_id': userId});
    return GatewaySpace.fromJson(_decodeMap(response));
  }

  /// A page of the space's members, by their highest role and then their ID;
  /// the next page starts after the last one's ID and [SpaceMemberWithUser.maxPos].
  Future<List<SpaceMemberWithUser>> getSpaceMembers(String spaceId,
      {String? afterId, int? afterPos}) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/members', 'get space members',
        query: {
          'count': membersPageSize,
          'after_id': afterId,
          'after_pos': afterPos,
        });
    return _decodeList(response, SpaceMemberWithUser.fromJson);
  }

  Future<void> leaveSpace(String spaceId) async {
    await request('DELETE', '/api/spaces/$spaceId/members/@me', 'leave space');
  }

  // Kicks and bans

  /// Removes a member from the space (needs Kick Members): [memberId] is
  /// their member ID, as [getSpaceMembers] gives it. They can join it again.
  /// Nobody kicks the space's owner or themselves, and anyone but the owner
  /// kicks only a member whose highest role is below their own (a 403
  /// otherwise; a member gone already, a 404). The space's members get
  /// SPACE_MEMBER_REMOVE, and the member SPACE_DELETE.
  Future<void> kickMember(String spaceId, String memberId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/members/$memberId', 'kick member');
  }

  /// Bans [userId] from the space (needs Ban Members), with [reason] or none:
  /// the API trims it and takes 512 characters at most, counted as
  /// [String.runes] counts them (a 400 past that), and an empty one is none.
  /// A member is removed from the space as [kickMember] removes them, with
  /// its refusals, and a user who isn't one can be banned too; neither can
  /// join until [unbanUser] lifts the ban. Answers the ban, and whether it's
  /// new (`created`, a 201): a user banned already keeps the ban they had,
  /// its reason included (a 200).
  Future<({SpaceBan ban, bool created})> banUser(String spaceId, String userId,
      {String? reason}) async {
    final response = await request(
        'PUT', '/api/spaces/$spaceId/bans/$userId', 'ban user',
        json: reason != null && reason.isNotEmpty ? {'reason': reason} : null);
    return (
      ban: SpaceBan.fromJson(_decodeMap(response)),
      created: response.statusCode == 201,
    );
  }

  /// Lifts [userId]'s ban from the space (needs Ban Members): they can join it
  /// again. A user who isn't banned is a 404 (`ban not found`).
  Future<void> unbanUser(String spaceId, String userId) async {
    await request('DELETE', '/api/spaces/$spaceId/bans/$userId', 'unban user');
  }

  /// A page of the space's bans (needs Ban Members), by the banned users' IDs:
  /// [count] of them, 1 to 100, from after the user ID [after] (from the first
  /// without it). The next page starts after the last one's [SpaceBan.userId],
  /// and a page shorter than [count] is the last.
  Future<List<SpaceBan>> getSpaceBans(String spaceId,
      {String? after, int count = 50}) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/bans', 'get space bans',
        query: {'count': count, 'after': after});
    return _decodeList(response, SpaceBan.fromJson);
  }

  // Voice moderation

  /// Mutes, deafens, moves or disconnects a member in the space's voice rooms:
  /// [memberId] is their member ID, as [getSpaceMembers] gives it. Answers the
  /// member as the request leaves them.
  ///
  /// [muted] and [deafened] (needs Mute Members) set a moderator's mute and
  /// deafen, which hold in every voice room of the space until someone lifts
  /// them; the space's members get SPACE_MEMBER_UPDATE. [roomId] (needs Move
  /// Members) moves them to that voice room of the space, which both of you
  /// can join, and their session gets VOICE_MOVE; [disconnect] takes them out
  /// of voice instead, with VOICE_SESSION_REPLACED (`"disconnected"`). Only
  /// the arguments given are sent, at least one of them (a 400 otherwise),
  /// and [roomId] with [disconnect] is an [ArgumentError], with nothing sent.
  /// A move or a disconnect of a member who isn't in voice does nothing.
  /// Nobody acts on the space's owner or themselves, and anyone but the owner
  /// only on a member whose highest role is below their own (a 403).
  Future<GatewayMember> setMemberVoice(String spaceId, String memberId,
      {bool? muted,
      bool? deafened,
      String? roomId,
      bool disconnect = false}) async {
    if (roomId != null && disconnect) {
      throw ArgumentError('a member is moved to roomId or disconnected');
    }
    final response = await request('PATCH',
        '/api/spaces/$spaceId/members/$memberId/voice', 'set member voice',
        json: {
          if (muted != null) 'muted': muted,
          if (deafened != null) 'deafened': deafened,
          // null disconnects them; left out, they stay where they are.
          if (roomId != null || disconnect) 'room_id': roomId,
        });
    return GatewayMember.fromJson(_decodeMap(response));
  }

  /// Updates the space. A new [banner] or [icon], or [removeBanner] or
  /// [removeIcon], sends a multipart form, whose progress [onProgress] gets:
  /// the bytes sent so far, and their total. Anything else goes as JSON.
  /// [defaultNotifications] is what its members are notified of until they
  /// choose: [NotificationLevel.all] or [NotificationLevel.mentions] (anything
  /// else is an [ArgumentError], and nothing is sent).
  Future<Map<String, dynamic>> updateSpace(
    String spaceId, {
    String? name,
    String? description,
    String? locale,
    File? banner,
    File? icon,
    bool removeBanner = false,
    bool removeIcon = false,
    NotificationLevel? defaultNotifications,
    void Function(int sent, int total)? onProgress,
  }) async {
    if (defaultNotifications != null &&
        defaultNotifications != NotificationLevel.all &&
        defaultNotifications != NotificationLevel.mentions) {
      throw ArgumentError.value(defaultNotifications.value,
          'defaultNotifications', 'must be all (0) or mentions (1)');
    }
    final path = '/api/spaces/$spaceId';
    final http.Response response;
    if (banner != null || icon != null || removeBanner || removeIcon) {
      response = await request('PATCH', path, 'update space',
          fields: {
            if (name != null && name.isNotEmpty) 'name': name,
            if (description != null) 'description': description,
            if (locale != null) 'locale': locale,
            if (removeBanner) 'remove_banner': 'true',
            if (removeIcon) 'remove_icon': 'true',
            if (defaultNotifications != null)
              'default_notifications': '${defaultNotifications.value}',
          },
          files: [
            if (banner != null) await _filePart('banner', banner),
            if (icon != null) await _filePart('icon', icon),
          ],
          onProgress: onProgress);
    } else {
      response = await request('PATCH', path, 'update space', json: {
        if (name != null) 'name': name,
        if (description != null) 'description': description,
        if (locale != null) 'locale': locale,
        if (defaultNotifications != null)
          'default_notifications': defaultNotifications.value,
      });
    }
    return _decodeMap(response);
  }

  // Space attachments

  /// The space's own uploads; with [bucket], only those in that bucket of the
  /// space's, by its ID (a space has no default storage: `"default"` is a
  /// 400).
  Future<List<Attachment>> getSpaceAttachments(String spaceId,
      {String? bucket}) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/attachments', 'get space attachments',
        query: {'bucket': bucket});
    return _decodeList(response, Attachment.fromJson);
  }

  /// The bytes the space's files take.
  Future<int> getSpaceStorageUsed(String spaceId) async {
    final response = await request('GET',
        '/api/spaces/$spaceId/attachments/storage', 'get space storage used');
    return _decodeMap(response)['total_size'] as int;
  }

  Future<void> deleteSpaceAttachment(
      String spaceId, String attachmentId) async {
    await request('DELETE', '/api/spaces/$spaceId/attachments/$attachmentId',
        'delete space attachment',
        timeout: _patient(slowAnswer));
  }

  Future<void> deleteAllSpaceAttachments(String spaceId) async {
    await request('DELETE', '/api/spaces/$spaceId/attachments',
        'delete all space attachments',
        timeout: _patient(_filesDeleted));
  }

  // Space buckets

  Future<List<StorageBucket>> getSpaceBuckets(String spaceId) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/buckets', 'get space buckets');
    return _decodeList(response, StorageBucket.fromJson);
  }

  Future<StorageBucket> createSpaceBucket(
      String spaceId, BucketPayload data) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/buckets', 'create space bucket',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageBucket.fromJson(_decodeMap(response));
  }

  Future<StorageBucket> updateSpaceBucket(
      String spaceId, String bucketId, BucketPayload data) async {
    final response = await request('PATCH',
        '/api/spaces/$spaceId/buckets/$bucketId', 'update space bucket',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageBucket.fromJson(_decodeMap(response));
  }

  /// Deletes a bucket of the space's. One with files is a 409 (`bucket has
  /// files`, their count in `files`) unless [deleteFiles] deletes them with
  /// it, which takes Manage Space Attachments too, deletes the emojis and
  /// stickers made from them, and is answered once each file is deleted, as
  /// long as their number takes; it's a 409 while one of them is something's
  /// image (an avatar, a banner, an icon), `in_use` saying what. A bucket a
  /// storage transfer uses is a 409 either way.
  Future<void> deleteSpaceBucket(String spaceId, String bucketId,
      {bool deleteFiles = false}) async {
    await request('DELETE', '/api/spaces/$spaceId/buckets/$bucketId',
        'delete space bucket',
        query: {if (deleteFiles) 'delete_files': true},
        timeout: deleteFiles ? _patient(_filesDeleted) : null);
  }

  Future<void> activateSpaceBucket(String spaceId, String bucketId) async {
    await request('POST', '/api/spaces/$spaceId/buckets/$bucketId/activate',
        'activate space bucket');
  }

  Future<void> deactivateSpaceBucket(String spaceId, String bucketId) async {
    await request('POST', '/api/spaces/$spaceId/buckets/$bucketId/deactivate',
        'deactivate space bucket');
  }

  // Space storage transfers: a person's, with Manage Space Buckets. A space
  // moves files only between its buckets: a source or a target is a bucket ID.

  /// Starts moving the space's files from one of its buckets to another, which
  /// takes Manage Space Attachments too, as the originals are deleted. Answers
  /// the transfer, queued; its STORAGE_TRANSFER_UPDATEs reach the user who
  /// started it. One whose files don't fit in its target is a
  /// [DuvetNotEnoughRoomException], and one while another runs a 409.
  Future<StorageTransfer> createSpaceTransfer(
      String spaceId, CreateTransferPayload data) async {
    final response = await request('POST',
        '/api/spaces/$spaceId/storage/transfers', 'create space transfer',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageTransfer.fromJson(_decodeMap(response));
  }

  /// The space's latest 20 transfers, newest first.
  Future<List<StorageTransfer>> getSpaceTransfers(String spaceId) async {
    final response = await request('GET',
        '/api/spaces/$spaceId/storage/transfers', 'get space transfers');
    return _decodeList(response, StorageTransfer.fromJson);
  }

  Future<StorageTransfer> getSpaceTransfer(
      String spaceId, String transferId) async {
    final response = await request(
        'GET',
        '/api/spaces/$spaceId/storage/transfers/$transferId',
        'get space transfer');
    return StorageTransfer.fromJson(_decodeMap(response));
  }

  /// A page of a transfer's files, by attachment ID: [limit] of them (1 to
  /// 1000, 100 when left out) after [after], the last one's ID for the next
  /// page, and only those in [status] (a [StorageTransferFileStatus]) when
  /// it's given.
  Future<List<StorageTransferFile>> getSpaceTransferFiles(
      String spaceId, String transferId,
      {int? status, String? after, int? limit}) async {
    final response = await request(
        'GET',
        '/api/spaces/$spaceId/storage/transfers/$transferId/files',
        'get space transfer files',
        query: {'status': status, 'after': after, 'limit': limit});
    return _decodeList(response, StorageTransferFile.fromJson);
  }

  /// Stops a transfer after the file it's on; what moved stays in the target.
  /// One that ended is a 409.
  Future<void> cancelSpaceTransfer(String spaceId, String transferId) async {
    await request(
        'POST',
        '/api/spaces/$spaceId/storage/transfers/$transferId/cancel',
        'cancel space transfer');
  }

  // -------------------------------------------------------------------------
  // Rooms
  // -------------------------------------------------------------------------

  Future<GatewayRoom> createRoom(String spaceId, String name, RoomType type,
      {String? parentId}) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/rooms', 'create room',
        json: {
          'name': name,
          'type': type.value,
          if (parentId != null && parentId.isNotEmpty) 'parent_id': parentId,
        });
    return GatewayRoom.fromJson(_decodeMap(response));
  }

  Future<void> deleteRoom(String spaceId, String roomId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/rooms/$roomId', 'delete room');
  }

  /// Updates the room. Only the arguments given are sent; [clearDescription]
  /// and [clearParent] send null for the description and the parent.
  Future<GatewayRoom> updateRoom(
    String spaceId,
    String roomId, {
    String? name,
    String? description,
    bool clearDescription = false,
    String? parentId,
    bool clearParent = false,
    int? position,
  }) async {
    final response = await request(
        'PATCH', '/api/spaces/$spaceId/rooms/$roomId', 'update room',
        json: {
          if (name != null) 'name': name,
          if (description != null || clearDescription)
            'description': description,
          if (parentId != null || clearParent) 'parent_id': parentId,
          if (position != null) 'position': position,
        });
    return GatewayRoom.fromJson(_decodeMap(response));
  }

  Future<GatewayRoomOverwrite> upsertRoomOverwrite(
    String spaceId,
    String roomId,
    String targetId,
    int targetType,
    int allowFlags,
    int denyFlags,
  ) async {
    final response = await request('PUT',
        '/api/spaces/$spaceId/rooms/$roomId/overwrites', 'upsert overwrite',
        json: {
          'target_id': targetId,
          'target_type': targetType,
          'allow_flags': allowFlags,
          'deny_flags': denyFlags,
        });
    return GatewayRoomOverwrite.fromJson(_decodeMap(response));
  }

  Future<void> deleteRoomOverwrite(
      String spaceId, String roomId, String targetId) async {
    await request(
        'DELETE',
        '/api/spaces/$spaceId/rooms/$roomId/overwrites/$targetId',
        'delete overwrite');
  }

  /// Makes an invite to the room that works for [maxAge] seconds (0: until it
  /// is revoked); answers its code.
  Future<String> createRoomInvite(
      String spaceId, String roomId, int maxAge) async {
    final response = await request('POST',
        '/api/spaces/$spaceId/rooms/$roomId/invites', 'create room invite',
        json: {'max_age': maxAge});
    return _decodeMap(response)['code'] as String;
  }

  // -------------------------------------------------------------------------
  // Messages
  // -------------------------------------------------------------------------

  /// A page of the room's messages before [before] (the newest without it),
  /// newest first: [count] of them, 1 to 100.
  Future<List<GatewayMessage>> getMessages(String roomId,
      {String? before, int count = 100}) async {
    final response = await request(
        'GET', '/api/rooms/$roomId/messages', 'get messages',
        query: {'count': count, 'before': before});
    return _decodeList(response, GatewayMessage.fromJson);
  }

  Future<List<GatewayMessage>> getMessagesAfter(
      String roomId, String after) async {
    final response = await request(
        'GET', '/api/rooms/$roomId/messages', 'get messages after',
        query: {'count': 100, 'after': after, 'order': 'asc'});
    return _decodeList(response, GatewayMessage.fromJson);
  }

  Future<GatewayMessage> getMessageById(String roomId, String messageId) async {
    final response = await request(
        'GET', '/api/rooms/$roomId/messages/$messageId', 'get message by ID');
    return GatewayMessage.fromJson(_decodeMap(response));
  }

  Future<MessageSearchResponse<GatewayMessage>> searchSpaceMessages(
      String spaceId, MessageSearch search) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/messages/search', 'search space messages',
        query: search.toQueryParameters());
    return MessageSearchResponse.fromJson(
        _decodeMap(response), GatewayMessage.fromJson);
  }

  /// A room's pinned messages, the last pinned first.
  Future<List<GatewayMessage>> getRoomPins(String roomId) async {
    final response =
        await request('GET', '/api/rooms/$roomId/pins', 'get room pins');
    return _decodeList(response, GatewayMessage.fromJson);
  }

  /// Pins a message of a room, which posts the room's pin notice.
  Future<void> pinRoomMessage(String roomId, String messageId) async {
    await request('PUT', '/api/rooms/$roomId/pins/$messageId', 'pin message');
  }

  Future<void> unpinRoomMessage(String roomId, String messageId) async {
    await request(
        'DELETE', '/api/rooms/$roomId/pins/$messageId', 'unpin message');
  }

  Future<List<GatewayMessage>> getMessageThread(
      String roomId, String messageId) async {
    final response = await request('GET',
        '/api/rooms/$roomId/messages/$messageId/thread', 'get message thread');
    return _decodeList(response, GatewayMessage.fromJson);
  }

  /// Sends a message to the room. With [files], it goes as a multipart form,
  /// each of its [embeds] in an `embeds` field as JSON. Its sticker is a
  /// Space's ([stickerAttachmentId]) or a default one ([defaultStickerId]),
  /// one at most.
  ///
  /// A reply ([messageReference]) mentions the author of the message it
  /// replies to, unless [allowedMentions] says otherwise
  /// (`AllowedMentions(repliedUser: false)`).
  ///
  /// [onProgress] gets the bytes of the request sent so far, and their total.
  /// Completing [abortTrigger] cancels the request: it then fails with an
  /// [http.RequestAbortedException].
  Future<GatewayMessage> sendMessage(
    String roomId,
    String content, {
    String? nonce,
    MessageReference? messageReference,
    AllowedMentions? allowedMentions,
    List<File>? files,
    List<Embed>? embeds,
    String? stickerAttachmentId,
    String? defaultStickerId,
    void Function(int sent, int total)? onProgress,
    Future<void>? abortTrigger,
  }) async {
    final response = await _sendMessage('/api/rooms/$roomId/messages', content,
        nonce: nonce,
        messageReference: messageReference,
        allowedMentions: allowedMentions,
        files: files,
        embeds: embeds,
        stickerAttachmentId: stickerAttachmentId,
        defaultStickerId: defaultStickerId,
        onProgress: onProgress,
        abortTrigger: abortTrigger);
    return GatewayMessage.fromJson(_decodeMap(response));
  }

  /// Forwards the message [messageId] of the room [fromRoomId] to the room: it
  /// posts a copy of its text, type, embeds, sticker and files, as the user's,
  /// whose [GatewayMessage.forwardedFrom] says where it came from. It takes
  /// viewing the message's room, of any space the user is in, besides sending
  /// messages in this one, and carries nothing of its own but [nonce]. It
  /// mentions nobody, and can't be edited.
  ///
  /// A message that's gone is a 404, and one in a room the user can't view a
  /// 403. A notice, a message made of components and one with nothing to copy
  /// can't be forwarded (a 400), nor can a conversation's messages, which are
  /// end-to-end encrypted.
  Future<GatewayMessage> forwardMessage(String roomId,
      {required String fromRoomId,
      required String messageId,
      String? nonce}) async {
    final response = await request(
        'POST', '/api/rooms/$roomId/messages', 'forward message',
        json: {
          'forward': {'room_id': fromRoomId, 'message_id': messageId},
          if (nonce != null) 'nonce': nonce,
        });
    return GatewayMessage.fromJson(_decodeMap(response));
  }

  /// Sends a voice message to the room: [audio] is a recording in [format],
  /// `webm` (WebM/Opus, as the desktop app records), `ogg` (Ogg/Opus) or `m4a`
  /// (AAC in MP4).
  Future<GatewayMessage> sendVoiceNote(String roomId, List<int> audio,
      {String? nonce, String format = 'webm'}) async {
    final response = await _sendVoiceNote('/api/rooms/$roomId/messages', audio,
        nonce: nonce, format: format);
    return GatewayMessage.fromJson(_decodeMap(response));
  }

  Future<GatewayMessage> updateMessage(
      String messageId, String content, String roomId) async {
    final response = await request(
        'PATCH', '/api/rooms/$roomId/messages/$messageId', 'update message',
        json: {'content': content});
    return GatewayMessage.fromJson(_decodeMap(response));
  }

  /// Tells the room the user is typing. Failures are ignored.
  Future<void> sendTypingIndicator(String roomId) async {
    await request('POST', '/api/rooms/$roomId/typing', 'send typing indicator')
        .then((_) {}, onError: (_) {});
  }

  /// Tells the room the user is recording a voice message. Failures are
  /// ignored.
  Future<void> sendRecordingIndicator(String roomId) async {
    await request(
            'POST', '/api/rooms/$roomId/recording', 'send recording indicator')
        .then((_) {}, onError: (_) {});
  }

  /// The image of the custom emoji [emojiId], of any space, which anyone may
  /// load with no session (`/emojis/<id>`, which sends it on to its
  /// attachment): how to draw a `<:id:>` of a message whose emoji the user's
  /// spaces don't have. One that's gone is a 404.
  Uri emojiImageUrl(String emojiId) =>
      router.urlFromPath('/emojis/${Uri.encodeComponent(emojiId)}', root: true);

  /// A new link to the attachment [attachmentId], signed for another 24 hours,
  /// as the API gives it: a path on its host, as a message's attachments have
  /// it (`/attachments/<id>?sig=…&exp=…`, `exp` in Unix seconds). Whoever can
  /// see the attachment's message gets one; anyone else gets a 404, as for an
  /// attachment that isn't there.
  Future<String> resignAttachment(String attachmentId) async {
    final response = await request(
        'POST',
        '/attachments/${Uri.encodeComponent(attachmentId)}/resign',
        'resign attachment',
        root: true);
    return _decodeMap(response)['url'] as String;
  }

  Future<void> deleteMessage(String messageId, String roomId) async {
    await request(
        'DELETE', '/api/rooms/$roomId/messages/$messageId', 'delete message');
  }

  /// Marks the room read up to [messageId]. Acks go out at most once per room
  /// every [ackInterval], with the newest message ID; failures are ignored.
  Future<void> ackRoom(String roomId, String messageId) =>
      _roomAcks(roomId, messageId);

  late final _roomAcks = AckThrottle((roomId, messageId) => request(
      'POST', '/api/rooms/$roomId/ack', 'ack room',
      json: {'message_id': messageId}).then((_) {}, onError: (_) {}));

  /// The unread mentions of each room and conversation, by its ID. Answers
  /// none when the request fails.
  Future<Map<String, int>> getMentionCounts() async {
    try {
      final response = await request(
          'GET', '/api/users/@me/mentions/counts', 'get mention counts');
      return _decodeMap(response)
          .map((key, value) => MapEntry(key, value as int));
    } on Exception {
      return {};
    }
  }

  // -------------------------------------------------------------------------
  // Reactions
  // -------------------------------------------------------------------------

  Future<void> addRoomReaction(
      String roomId, String messageId, String emojiName,
      {String? emojiId}) async {
    await request('PUT', '/api/rooms/$roomId/messages/$messageId/reactions',
        'add reaction',
        json: {'emoji_name': emojiName, 'emoji_id': emojiId});
  }

  /// Takes back the user's reaction with [emoji]: a custom emoji's ID, which
  /// takes back that one alone (two of one name, from two spaces, are two
  /// reactions), or a Unicode emoji. A name also works, as apps from before
  /// reactions went by ID take one back: the user leaves every reaction on the
  /// message that someone added under that name, whatever name the user's own
  /// was added under.
  Future<void> removeRoomReaction(
      String roomId, String messageId, String emoji) async {
    await request(
        'DELETE',
        '/api/rooms/$roomId/messages/$messageId/reactions/'
            '${Uri.encodeComponent(emoji)}',
        'remove reaction');
  }

  Future<void> addConversationReaction(
      String convId, String messageId, String emojiName,
      {String? emojiId}) async {
    await request(
        'PUT',
        '/api/users/@me/conversations/$convId/messages/$messageId/reactions',
        'add conversation reaction',
        json: {'emoji_name': emojiName, 'emoji_id': emojiId});
  }

  /// A conversation's [removeRoomReaction]: [emoji] is a custom emoji's ID or a
  /// Unicode emoji.
  Future<void> removeConversationReaction(
      String convId, String messageId, String emoji) async {
    await request(
        'DELETE',
        '/api/users/@me/conversations/$convId/messages/$messageId/reactions/'
            '${Uri.encodeComponent(emoji)}',
        'remove conversation reaction');
  }

  // -------------------------------------------------------------------------
  // Roles
  // -------------------------------------------------------------------------

  Future<GatewayRole> createRole(
    String spaceId,
    String name, {
    int? permissions,
    int? colorFrom,
    int? colorVia,
    int? colorTo,
    bool? hoisted,
  }) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/roles', 'create role',
        json: {
          'name': name,
          if (permissions != null) 'permissions': permissions,
          if (colorFrom != null) 'color_from': colorFrom,
          if (colorVia != null) 'color_via': colorVia,
          if (colorTo != null) 'color_to': colorTo,
          if (hoisted != null) 'hoisted': hoisted,
        });
    return GatewayRole.fromJson(_decodeMap(response));
  }

  /// Updates the role. Only the arguments given are sent; with [clearColors],
  /// the null colors clear those of the role.
  Future<GatewayRole> updateRole(
    String spaceId,
    String roleId, {
    String? name,
    int? permissions,
    int? colorFrom,
    int? colorVia,
    int? colorTo,
    bool? hoisted,
    int? position,
    bool clearColors = false,
  }) async {
    final response = await request(
        'PATCH', '/api/spaces/$spaceId/roles/$roleId', 'update role',
        json: {
          if (name != null) 'name': name,
          if (permissions != null) 'permissions': permissions,
          if (colorFrom != null || clearColors) 'color_from': colorFrom,
          if (colorVia != null || clearColors) 'color_via': colorVia,
          if (colorTo != null || clearColors) 'color_to': colorTo,
          if (hoisted != null) 'hoisted': hoisted,
          if (position != null) 'position': position,
          if (clearColors) 'clear_colors': true,
        });
    return GatewayRole.fromJson(_decodeMap(response));
  }

  Future<void> deleteRole(String spaceId, String roleId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/roles/$roleId', 'delete role');
  }

  Future<void> assignRoleToMember(
      String spaceId, String roleId, String memberId) async {
    await request('PUT', '/api/spaces/$spaceId/members/$memberId/roles/$roleId',
        'assign role to member');
  }

  Future<void> removeRoleFromMember(
      String spaceId, String roleId, String memberId) async {
    await request(
        'DELETE',
        '/api/spaces/$spaceId/members/$memberId/roles/$roleId',
        'remove role from member');
  }

  // -------------------------------------------------------------------------
  // Space emojis
  // -------------------------------------------------------------------------

  Future<List<SpaceEmoji>> listEmojis(String spaceId) async {
    final response =
        await request('GET', '/api/spaces/$spaceId/emojis', 'list emojis');
    return _decodeList(response, SpaceEmoji.fromJson);
  }

  /// The emojis of every space the user is in, by space then name: what they
  /// can write with in any room, direct message or group. People only.
  Future<List<SpaceEmoji>> listMyEmojis() async {
    final response =
        await request('GET', '/api/users/@me/emojis', 'list my emojis');
    return _decodeList(response, SpaceEmoji.fromJson);
  }

  /// [onProgress] gets the bytes of the request sent so far, and their total.
  Future<SpaceEmoji> createEmoji(String spaceId, String name, File file,
      {void Function(int sent, int total)? onProgress}) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/emojis', 'create emoji',
        fields: {'name': name},
        files: [await _filePart('file', file)],
        onProgress: onProgress);
    return SpaceEmoji.fromJson(_decodeMap(response));
  }

  Future<SpaceEmoji> updateEmoji(
      String spaceId, String emojiId, String name) async {
    final response = await request(
        'PATCH', '/api/spaces/$spaceId/emojis/$emojiId', 'update emoji',
        json: {'name': name});
    return SpaceEmoji.fromJson(_decodeMap(response));
  }

  Future<void> deleteEmoji(String spaceId, String emojiId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/emojis/$emojiId', 'delete emoji');
  }

  // -------------------------------------------------------------------------
  // Space stickers
  // -------------------------------------------------------------------------

  Future<List<SpaceSticker>> listStickers(String spaceId) async {
    final response =
        await request('GET', '/api/spaces/$spaceId/stickers', 'list stickers');
    return _decodeList(response, SpaceSticker.fromJson);
  }

  /// The stickers of every space the user is in, by space then name: a message
  /// anywhere may send any of them. People only.
  Future<List<SpaceSticker>> listMyStickers() async {
    final response =
        await request('GET', '/api/users/@me/stickers', 'list my stickers');
    return _decodeList(response, SpaceSticker.fromJson);
  }

  /// The default stickers: the packs the API ships, which anyone may send
  /// anywhere, in a room or a conversation, whatever Space they're in
  /// (`GET /api/stickers/default`, which needs no session). A message sends
  /// one by its [DefaultSticker.id] ([sendMessage]'s `defaultStickerId`,
  /// [EncryptedMessage.defaultStickerId]). Kept by clients: the API lets it be
  /// cached for an hour.
  Future<DefaultStickerManifest> listDefaultStickers() async {
    final response =
        await request('GET', '/api/stickers/default', 'list default stickers');
    return DefaultStickerManifest.fromJson(_decodeMap(response));
  }

  /// The URL of [sticker]'s picture for a dark background when [dark], else
  /// for a light one, in [format] (`/stickers/<pack>/<sticker>/<file>?v=…`,
  /// which needs no session and never changes: a client may keep it for good).
  Uri defaultStickerUrl(DefaultSticker sticker,
          {required bool dark,
          DefaultStickerFormat format = DefaultStickerFormat.svg}) =>
      router.urlFromPath(_defaultStickerFiles(sticker, format).of(dark: dark),
          root: true);

  /// The bytes of [sticker]'s picture, as [defaultStickerUrl] names it: what a
  /// client draws from memory, an SVG (which a browser plays) or a WebP.
  Future<Uint8List> fetchDefaultSticker(DefaultSticker sticker,
      {required bool dark,
      DefaultStickerFormat format = DefaultStickerFormat.svg}) async {
    final response = await request(
        'GET',
        _defaultStickerFiles(sticker, format).of(dark: dark),
        'fetch default sticker',
        root: true);
    return response.bodyBytes;
  }

  DefaultStickerThemeFiles _defaultStickerFiles(
          DefaultSticker sticker, DefaultStickerFormat format) =>
      switch (format) {
        DefaultStickerFormat.svg => sticker.files.svg,
        DefaultStickerFormat.webp => sticker.files.webp,
        DefaultStickerFormat.still => sticker.files.still,
      };

  /// [onProgress] gets the bytes of the request sent so far, and their total.
  Future<SpaceSticker> createSticker(String spaceId, String name, File file,
      {void Function(int sent, int total)? onProgress}) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/stickers', 'create sticker',
        fields: {'name': name},
        files: [await _filePart('file', file)],
        onProgress: onProgress);
    return SpaceSticker.fromJson(_decodeMap(response));
  }

  Future<SpaceSticker> updateSticker(
      String spaceId, String stickerId, String name) async {
    final response = await request(
        'PATCH', '/api/spaces/$spaceId/stickers/$stickerId', 'update sticker',
        json: {'name': name});
    return SpaceSticker.fromJson(_decodeMap(response));
  }

  Future<void> deleteSticker(String spaceId, String stickerId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/stickers/$stickerId', 'delete sticker');
  }

  // -------------------------------------------------------------------------
  // Invites
  // -------------------------------------------------------------------------

  Future<InviteInfo> getInvite(String code) async {
    final response = await request(
        'GET', '/api/invites/${Uri.encodeComponent(code)}', 'get invite');
    return InviteInfo.fromJson(_decodeMap(response));
  }

  Future<InviteInfo> joinInvite(String code) async {
    final response = await request('POST',
        '/api/invites/${Uri.encodeComponent(code)}/join', 'join invite');
    return InviteInfo.fromJson(_decodeMap(response));
  }

  /// The space's invites that still work (needs Manage Invites).
  Future<List<InviteLink>> listSpaceInvites(String spaceId) async {
    final response =
        await request('GET', '/api/spaces/$spaceId/invites', 'list invites');
    return _decodeList(response, InviteLink.fromJson);
  }

  Future<void> revokeInvite(String spaceId, String inviteId) async {
    await request(
        'DELETE', '/api/spaces/$spaceId/invites/$inviteId', 'revoke invite');
  }

  // -------------------------------------------------------------------------
  // Webhooks
  // -------------------------------------------------------------------------

  Future<List<Webhook>> listWebhooks(String spaceId, String roomId) async {
    final response = await request(
        'GET', '/api/spaces/$spaceId/rooms/$roomId/webhooks', 'list webhooks');
    return _decodeList(response, Webhook.fromJson);
  }

  Future<WebhookCreateResponse> createWebhook(
      String spaceId, String roomId, String username,
      {File? avatar}) async {
    final response = await request(
        'POST', '/api/spaces/$spaceId/rooms/$roomId/webhooks', 'create webhook',
        fields: {'username': username},
        files: [if (avatar != null) await _filePart('avatar', avatar)]);
    return WebhookCreateResponse.fromJson(_decodeMap(response));
  }

  Future<Webhook> updateWebhook(
    String spaceId,
    String roomId,
    String webhookId, {
    String? username,
    File? avatar,
    bool removeAvatar = false,
  }) async {
    final response = await request(
        'PATCH',
        '/api/spaces/$spaceId/rooms/$roomId/webhooks/$webhookId',
        'update webhook',
        fields: {
          if (username != null && username.isNotEmpty) 'username': username,
          if (removeAvatar) 'remove_avatar': 'true',
        },
        files: [
          if (avatar != null) await _filePart('avatar', avatar)
        ]);
    return Webhook.fromJson(_decodeMap(response));
  }

  Future<void> deleteWebhook(
      String spaceId, String roomId, String webhookId) async {
    await request(
        'DELETE',
        '/api/spaces/$spaceId/rooms/$roomId/webhooks/$webhookId',
        'delete webhook');
  }

  /// Answers the webhook's new token.
  Future<String> resetWebhookToken(
      String spaceId, String roomId, String webhookId) async {
    final response = await request(
        'POST',
        '/api/spaces/$spaceId/rooms/$roomId/webhooks/$webhookId/reset-token',
        'reset webhook token');
    return _decodeMap(response)['token'] as String;
  }

  // -------------------------------------------------------------------------
  // Interactions & commands
  // -------------------------------------------------------------------------

  /// Uses a component of a bot's message in a room. The API waits up to 3
  /// seconds for the bot's first response and answers it: its type, and the
  /// modal when the bot opened one ([InteractionReply.isModal]); without a
  /// response, 504.
  Future<InteractionReply> useComponent(
          String roomId, String messageId, ComponentUse data) =>
      _component('use component', roomId, messageId, data);

  /// [useComponent], answering only the type of the bot's first response.
  Future<int> sendComponentInteraction(
          String roomId, String messageId, ComponentUse data) =>
      _component('send component interaction', roomId, messageId, data)
          .then((reply) => reply.type);

  /// Uses an application's command in a room, and answers the bot's first
  /// response, as [useComponent] does.
  Future<InteractionReply> useCommand(
          String roomId, String applicationId, CommandUse data) =>
      _command('use command', roomId, applicationId, data);

  /// [useCommand], answering only the type of the bot's first response.
  Future<int> sendCommandInteraction(
          String roomId, String applicationId, CommandUse data) =>
      _command('send command interaction', roomId, applicationId, data)
          .then((reply) => reply.type);

  /// Submits a modal the application's bot opened in a room: [customId] is the
  /// modal's, and [components] its labels with what was entered in their
  /// inputs, as the API takes them. [messageId] is the message whose component
  /// opened it, if one did. A modal is submitted once; answers the bot's first
  /// response, as [useComponent] does.
  Future<InteractionReply> submitModal(String roomId, String applicationId,
          String customId, List<Map<String, dynamic>> components,
          {String? messageId}) =>
      _interact('submit modal', {
        'type': 5,
        'room_id': roomId,
        'application_id': applicationId,
        if (messageId != null) 'message_id': messageId,
        'data': {'custom_id': customId, 'components': components},
      });

  Future<InteractionReply> _component(
          String action, String roomId, String messageId, ComponentUse data) =>
      _interact(action, {
        'type': 3,
        'room_id': roomId,
        'message_id': messageId,
        'data': data.toJson(),
      });

  Future<InteractionReply> _command(String action, String roomId,
      String applicationId, CommandUse data) async {
    try {
      return await _interact(action, {
        'type': 2,
        'room_id': roomId,
        'application_id': applicationId,
        'data': data.toJson(),
      });
    } catch (_) {
      // The command may have changed or gone: the next use asks for the
      // lists again.
      _spaceCommands.clear();
      rethrow;
    }
  }

  Future<InteractionReply> _interact(
      String action, Map<String, dynamic> json) async {
    final response =
        await request('POST', '/api/interactions', action, json: json);
    return InteractionReply.fromJson(_decodeMap(response));
  }

  /// The space's commands, kept for a few minutes, or until
  /// [forgetSpaceCommands] (the space's members changed: a bot came or
  /// went). A failed request isn't kept.
  Future<SpaceCommands> getSpaceCommands(String spaceId) {
    final cached = _spaceCommands[spaceId];
    if (cached != null && DateTime.now().difference(cached.at) < _commandsTTL) {
      return cached.list;
    }
    final list =
        request('GET', '/api/spaces/$spaceId/commands', 'get space commands')
            .then((response) => SpaceCommands.fromJson(_decodeMap(response)));
    _spaceCommands[spaceId] = (at: DateTime.now(), list: list);
    list.catchError((Object _) {
      if (identical(_spaceCommands[spaceId]?.list, list)) {
        _spaceCommands.remove(spaceId);
      }
      return const SpaceCommands(applications: [], commands: []);
    }).ignore();
    return list;
  }

  void forgetSpaceCommands(String spaceId) {
    _spaceCommands.remove(spaceId);
  }

  static const _commandsTTL = Duration(minutes: 5);
  final _spaceCommands =
      <String, ({DateTime at, Future<SpaceCommands> list})>{};

  // -------------------------------------------------------------------------
  // Friends
  // -------------------------------------------------------------------------

  /// Answers the bare request, without the other user's details.
  Future<FriendRequest> sendFriendRequest(String userId) async {
    final response = await request(
        'POST', '/api/users/@me/friends/requests', 'send friend request',
        json: {'user_id': userId});
    return FriendRequest.fromJson(_decodeMap(response));
  }

  Future<List<FriendRequest>> getPendingRequests() async {
    final response = await request(
        'GET', '/api/users/@me/friends/requests', 'get pending requests');
    return _decodeList(response, FriendRequest.fromJson);
  }

  Future<List<FriendRequest>> getSentRequests() async {
    final response = await request(
        'GET', '/api/users/@me/friends/requests/sent', 'get sent requests');
    return _decodeList(response, FriendRequest.fromJson);
  }

  Future<Friend> acceptFriendRequest(String requestId) async {
    final response = await request(
        'POST',
        '/api/users/@me/friends/requests/$requestId/accept',
        'accept friend request');
    return Friend.fromJson(_decodeMap(response));
  }

  Future<void> rejectFriendRequest(String requestId) async {
    await request('DELETE', '/api/users/@me/friends/requests/$requestId',
        'reject friend request');
  }

  Future<List<Friend>> getFriends() async {
    final response =
        await request('GET', '/api/users/@me/friends', 'get friends');
    return _decodeList(response, Friend.fromJson);
  }

  Future<void> unfriend(String userId) async {
    await request('DELETE', '/api/users/@me/friends/$userId', 'unfriend');
  }

  // -------------------------------------------------------------------------
  // Conversations
  // -------------------------------------------------------------------------

  Future<List<Conversation>> getConversations() async {
    final response = await request(
        'GET', '/api/users/@me/conversations', 'get conversations');
    return _decodeList(response, Conversation.fromJson);
  }

  Future<Conversation> createDM(String userId) async {
    final response = await request(
        'POST', '/api/users/@me/conversations', 'create DM',
        json: {'type': ConversationType.dm.value, 'user_id': userId});
    return Conversation.fromJson(_decodeMap(response));
  }

  Future<Conversation> createGroup(String name, List<String> userIds) async {
    final response = await request(
        'POST', '/api/users/@me/conversations', 'create group',
        json: {
          'type': ConversationType.group.value,
          'name': name,
          'user_ids': userIds,
        });
    return Conversation.fromJson(_decodeMap(response));
  }

  Future<Conversation> updateConversation(
      String conversationId, String name) async {
    final response = await request('PATCH',
        '/api/users/@me/conversations/$conversationId', 'update conversation',
        json: {'name': name});
    return Conversation.fromJson(_decodeMap(response));
  }

  /// Leaves without a statement, which the API with end-to-end encryption
  /// takes only where the conversation has no group yet. Where it has one,
  /// the user leaves with their statement: `E2eApi.leave`.
  Future<void> leaveConversation(String conversationId) async {
    await request(
        'DELETE',
        '/api/users/@me/conversations/$conversationId/members/@me',
        'leave conversation');
  }

  /// A page of the conversation's messages before [before] (the newest
  /// without it), newest first: [count] of them, 1 to 100.
  Future<List<DirectMessage>> getDirectMessages(String conversationId,
      {String? before, int count = 100}) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/messages',
        'get direct messages',
        query: {'count': count, 'before': before});
    return _decodeList(response, DirectMessage.fromJson);
  }

  /// A page of the user's calls: the call notices ([MessageType.call]) of
  /// every conversation they're in, each since they joined it, newest first.
  /// [limit] of them, 1 to 100 (a 400 past those), from before the message ID
  /// [before] (the newest without it). The next page starts before the last
  /// one's [DirectMessage.id], and a page shorter than [limit] is the last. A
  /// call that ends since reaches the conversation as its DM_MESSAGE_CREATE.
  Future<List<DirectMessage>> getCallHistory(
      {String? before, int limit = 50}) async {
    final response = await request(
        'GET', '/api/users/@me/calls', 'get call history',
        query: {'limit': limit, 'before': before});
    return _decodeList(response, DirectMessage.fromJson);
  }

  Future<DirectMessage> getDirectMessageById(
      String conversationId, String messageId) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/messages/$messageId',
        'get direct message by ID');
    return DirectMessage.fromJson(_decodeMap(response));
  }

  /// A conversation message's reply thread, oldest first, as a room's thread
  /// is.
  Future<List<DirectMessage>> getConversationMessageThread(
      String conversationId, String messageId) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/messages/$messageId/thread',
        'get conversation message thread');
    return _decodeList(response, DirectMessage.fromJson);
  }

  /// A conversation's pinned messages, the last pinned first.
  Future<List<DirectMessage>> getConversationPins(String conversationId) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/pins',
        'get conversation pins');
    return _decodeList(response, DirectMessage.fromJson);
  }

  /// Pins a message of a conversation, which posts the conversation's pin
  /// notice.
  Future<void> pinConversationMessage(
      String conversationId, String messageId) async {
    await request(
        'PUT',
        '/api/users/@me/conversations/$conversationId/pins/$messageId',
        'pin conversation message');
  }

  Future<void> unpinConversationMessage(
      String conversationId, String messageId) async {
    await request(
        'DELETE',
        '/api/users/@me/conversations/$conversationId/pins/$messageId',
        'unpin conversation message');
  }

  /// Only a search without words: the API with end-to-end encryption can't
  /// read a conversation's text, which the device searches, and refuses a
  /// [MessageSearch.query] (a 400). In a conversation, `has` takes `file` and
  /// `sticker`.
  Future<MessageSearchResponse<DirectMessage>> searchConversationMessages(
      String conversationId, MessageSearch search) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/messages/search',
        'search conversation messages',
        query: search.toQueryParameters());
    return MessageSearchResponse.fromJson(
        _decodeMap(response), DirectMessage.fromJson);
  }

  Future<List<DirectMessage>> getDirectMessagesAfter(
      String conversationId, String after) async {
    final response = await request(
        'GET',
        '/api/users/@me/conversations/$conversationId/messages/after',
        'get direct messages after',
        query: {'count': 100, 'after': after});
    return _decodeList(response, DirectMessage.fromJson);
  }

  /// Tells the conversation the user is typing.
  Future<void> sendConversationTyping(String conversationId) async {
    await request('POST', '/api/users/@me/conversations/$conversationId/typing',
        'send conversation typing');
  }

  /// Tells the conversation the user is recording a voice message.
  Future<void> sendConversationRecording(String conversationId) async {
    await request(
        'POST',
        '/api/users/@me/conversations/$conversationId/recording',
        'send conversation recording');
  }

  /// Deletes a notice: a pin's, a call's or a history share's (a group's owner,
  /// and in a DM either member), from a session bound to a listed device. The
  /// API with end-to-end encryption deletes an encrypted message only with its
  /// tombstone: `E2eApi.deleteMessage`.
  Future<void> deleteDirectMessage(
      String conversationId, String messageId) async {
    await request(
        'DELETE',
        '/api/users/@me/conversations/$conversationId/messages/$messageId',
        'delete direct message');
  }

  /// Marks the conversation read up to [messageId]. Acks go out at most once
  /// per conversation every [ackInterval], with the newest message ID;
  /// failures are ignored.
  Future<void> ackConversation(String conversationId, String messageId) =>
      _conversationAcks(conversationId, messageId);

  late final _conversationAcks = AckThrottle((conversationId, messageId) =>
      request('POST', '/api/users/@me/conversations/$conversationId/ack',
              'ack conversation', json: {'message_id': messageId})
          .then((_) {}, onError: (_) {}));

  // -------------------------------------------------------------------------
  // Users
  // -------------------------------------------------------------------------

  Future<UserMeResult> me() async {
    final response = await request('GET', '/api/users/@me', 'get me');
    return UserMeResult.fromJson(_decodeMap(response));
  }

  /// Updates the user. Only the arguments given are sent, and the API keeps
  /// what's left out, but an API from before bios clears the alias when it's
  /// left out: send it to keep it. [clearAlias] sends null for the alias, and
  /// [clearAvatar] and [clearBanner] send null, which removes the picture.
  /// [bio] is the bio: the API trims it and takes [maxBioLength] characters at
  /// most (a 400 past that), and an empty one clears it.
  ///
  /// [statusText] and [statusEmoji] are the custom status, and an empty one
  /// clears it. The API trims the text and takes one line of
  /// [maxStatusTextLength] characters at most; the emoji is one Unicode emoji,
  /// which it keeps fully qualified, or the ID of a custom emoji of a space
  /// the user is in. Anything else is a 400. An API from before custom
  /// statuses ignores both.
  ///
  /// [mentionStyle] is how the user's `@mention` looks, sent whole, and
  /// [clearMentionStyle] sends null, for each client's own look. The API takes
  /// 1 to [maxMentionColors] colors, each `#rrggbb`, and an emoji as
  /// [statusEmoji] is, or none; anything else is a 400. An API from before
  /// mention styles ignores it.
  Future<UserMeResult> updateUser({
    String? username,
    String? alias,
    bool clearAlias = false,
    String? avatar,
    bool clearAvatar = false,
    String? banner,
    bool clearBanner = false,
    String? bio,
    String? statusText,
    String? statusEmoji,
    MentionStyle? mentionStyle,
    bool clearMentionStyle = false,
  }) async {
    final response =
        await request('PATCH', '/api/users/@me', 'update user', json: {
      if (username != null) 'username': username,
      if (alias != null || clearAlias) 'alias': alias,
      if (avatar != null || clearAvatar) 'avatar': avatar,
      if (banner != null || clearBanner) 'banner': banner,
      if (bio != null) 'bio': bio,
      if (statusText != null) 'status_text': statusText,
      if (statusEmoji != null) 'status_emoji': statusEmoji,
      if (mentionStyle != null || clearMentionStyle)
        'mention_style': mentionStyle?.toJson(),
    });
    return UserMeResult.fromJson(_decodeMap(response));
  }

  /// Deletes the user's account, at once and for good. [password] is the
  /// account's (a wrong one is a 400, 10 tries a day), and [statements] a leave
  /// statement for each group whose conversation has an MLS group, signed by
  /// the session's device, which must be on the account's device list (a 403
  /// otherwise). An account that owns Spaces or Teams gets a
  /// [DuvetAccountOwnsPlacesException], one missing statements a
  /// [DuvetStatementsNeededException], and one whose statement a group refused
  /// a [DuvetLeaveRefusedException]: nothing is deleted then. A person's call
  /// only: a bot gets a 403.
  Future<void> deleteAccount(String password,
      {List<AccountLeaveStatement> statements = const []}) async {
    const action = 'delete account';
    try {
      await request('DELETE', '/api/users/@me', action,
          json: {
            'password': password,
            'statements': [
              for (final s in statements)
                {'conversation_id': s.conversationId, 'statement': s.statement}
            ],
          },
          timeout: _patient(_accountDeleted));
    } on DuvetAuthException catch (e) {
      // A group that holds no leaf of the session's device is a 403 naming it.
      if (_jsonObject(e.body ?? '')
          case {'conversation_id': final String conversationId}) {
        throw DuvetLeaveRefusedException(
            action: action,
            statusCode: e.statusCode,
            body: e.body,
            retryAfter: e.retryAfter,
            conversationId: conversationId);
      }
      rethrow;
    }
  }

  /// Chooses the user's status: [UserStatus.online], [UserStatus.dnd] (do not
  /// disturb) or [UserStatus.idle], which the people they share a space with
  /// see while they're connected, or [UserStatus.invisible], with which they
  /// see the user offline. Every session of the user gets what the others see
  /// as USER_STATUS_UPDATE. Answers the user, with [UserMeResult.status].
  /// Offline isn't a choice (an [ArgumentError]: the gateway says it when they
  /// have no connection), and a bot can't choose (403).
  Future<UserMeResult> setStatus(UserStatus status) async {
    if (status.value < UserStatus.online.value ||
        status.value > UserStatus.invisible.value) {
      throw ArgumentError.value(status.value, 'status',
          'must be online (1), dnd (2), idle (3) or invisible (4)');
    }
    final response = await request('PUT', '/api/users/@me/status', 'set status',
        json: {'status': status.value});
    return UserMeResult.fromJson(_decodeMap(response));
  }

  // Notification levels (a bot gets 403 from all three)

  /// The notification levels the user chose, one for each place they chose
  /// one for. A place without one notifies by its default (see
  /// [NotificationLevel]).
  Future<List<NotificationSetting>> getNotificationSettings() async {
    final response = await request('GET',
        '/api/users/@me/notification-settings', 'get notification settings');
    return _decodeList(response, NotificationSetting.fromJson);
  }

  /// Sets the user's notification [level] for a place: [targetId] is a
  /// space's, a room's or a conversation's ID, as [target] says. An ID of
  /// another kind, or of a place that's gone, is a 404; a space or a
  /// conversation they're not in, or a room they can't view, a 403. Every
  /// session of theirs gets NOTIFICATION_SETTINGS_UPDATE.
  Future<NotificationSetting> setNotificationLevel(String targetId,
      NotificationTarget target, NotificationLevel level) async {
    final response = await request(
        'PUT',
        '/api/users/@me/notification-settings/$targetId',
        'set notification level',
        json: {'target_type': target.value, 'level': level.value});
    return NotificationSetting.fromJson(_decodeMap(response));
  }

  /// Clears the user's notification level for [targetId], which notifies by
  /// its default again; one that isn't set is left as it is. Every session of
  /// theirs gets NOTIFICATION_SETTINGS_UPDATE without a level, when there was
  /// one.
  Future<void> clearNotificationLevel(String targetId) async {
    await request('DELETE', '/api/users/@me/notification-settings/$targetId',
        'clear notification level');
  }

  // Favourites (a bot gets 403 from all three)

  /// The user's favourite emojis and stickers, all of them, in the order they
  /// added them. FAVOURITE_ADD and FAVOURITE_REMOVE keep the list current
  /// while a client is connected.
  Future<List<Favourite>> getFavourites() async {
    final response =
        await request('GET', '/api/users/@me/favourites', 'get favourites');
    return _decodeList(response, Favourite.fromJson);
  }

  /// Makes an emoji or a sticker a favourite of the user's: [target] names it
  /// as its [kind] says (see [FavouriteKind]). It has to be there (a 404
  /// otherwise), and theirs to use: a custom emoji or a space's sticker of a
  /// space they aren't in is a 403. A user has 200 emojis and 100 stickers at
  /// most (a 400 past either), a deleted one counting until it's removed. One
  /// they have already is answered as it was. Every session of theirs gets
  /// FAVOURITE_ADD for a new one.
  Future<Favourite> addFavourite(FavouriteKind kind, String target) async {
    final response =
        await request('PUT', _favouritePath(kind, target), 'add favourite');
    return Favourite.fromJson(_decodeMap(response));
  }

  /// Removes one of the user's favourites, whatever became of its emoji, its
  /// sticker or its space; one they don't have is left as it is. Every session
  /// of theirs gets FAVOURITE_REMOVE when they had it.
  Future<void> removeFavourite(FavouriteKind kind, String target) async {
    await request('DELETE', _favouritePath(kind, target), 'remove favourite');
  }

  String _favouritePath(FavouriteKind kind, String target) =>
      '/api/users/@me/favourites/${kind.value}/${Uri.encodeComponent(target)}';

  /// Makes [fid], the phone's Firebase Installation ID, the session's push
  /// registration: the user's messages that notify reach the phone as FCM data
  /// messages while they have no computer with Duvet open. A session has one:
  /// a new one replaces it, and a FID another account registered moves to this
  /// one. Signing out or a new password deletes it. A bot gets a 403.
  Future<void> setPushRegistration(String fid) async {
    await request(
        'PUT', '/api/users/@me/push-registration', 'set push registration',
        json: {'fid': fid});
  }

  /// Deletes the session's push registration, if it has one.
  Future<void> deletePushRegistration() async {
    await request('DELETE', '/api/users/@me/push-registration',
        'delete push registration');
  }

  /// Sets the user's avatar or banner ([kind]) to the image as given: the API
  /// stores it whole, so crop it first. [onProgress] gets the bytes of the
  /// request sent so far, and their total.
  Future<UserMeResult> uploadProfileImage(
    ProfileImageKind kind,
    List<int> bytes,
    String filename, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final response = await request(
        'PATCH', '/api/users/@me', 'upload profile image',
        files: [(field: kind.name, bytes: bytes, filename: filename)],
        onProgress: onProgress);
    return UserMeResult.fromJson(_decodeMap(response));
  }

  Future<StorageStatus> getMyStorageStatus() async {
    final response =
        await request('GET', '/api/users/@me/storage', 'get storage status');
    return StorageStatus.fromJson(_decodeMap(response));
  }

  /// The user's files; with [bucket], only those in that storage: `"default"`,
  /// Duvet's, or one of the user's buckets, by its ID (anyone else's is a
  /// 404).
  Future<List<Attachment>> getMyAttachments({String? bucket}) async {
    final response = await request(
        'GET', '/api/users/@me/attachments', 'get attachments',
        query: {'bucket': bucket});
    return _decodeList(response, Attachment.fromJson);
  }

  Future<void> deleteMyAttachment(String id) async {
    await request(
        'DELETE', '/api/users/@me/attachments/$id', 'delete attachment',
        timeout: _patient(slowAnswer));
  }

  Future<void> deleteAllMyAttachments() async {
    await request(
        'DELETE', '/api/users/@me/attachments', 'delete all attachments',
        timeout: _patient(_filesDeleted));
  }

  // Storage buckets

  Future<List<StorageBucket>> getMyBuckets() async {
    final response =
        await request('GET', '/api/users/@me/buckets', 'get buckets');
    return _decodeList(response, StorageBucket.fromJson);
  }

  Future<StorageBucket> createMyBucket(BucketPayload data) async {
    final response = await request(
        'POST', '/api/users/@me/buckets', 'create bucket',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageBucket.fromJson(_decodeMap(response));
  }

  Future<StorageBucket> updateMyBucket(String id, BucketPayload data) async {
    final response = await request(
        'PATCH', '/api/users/@me/buckets/$id', 'update bucket',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageBucket.fromJson(_decodeMap(response));
  }

  /// Deletes one of the user's buckets. One with files is a 409 (`bucket has
  /// files`, their count in `files`) unless [deleteFiles] deletes them with
  /// it, which is answered once each file is deleted, as long as their number
  /// takes; it's a 409 while one of them is something's image (an avatar, a
  /// banner), `in_use` saying what. A bucket a storage transfer uses is a 409
  /// either way.
  Future<void> deleteMyBucket(String id, {bool deleteFiles = false}) async {
    await request('DELETE', '/api/users/@me/buckets/$id', 'delete bucket',
        query: {if (deleteFiles) 'delete_files': true},
        timeout: deleteFiles ? _patient(_filesDeleted) : null);
  }

  Future<void> activateMyBucket(String id) async {
    await request(
        'POST', '/api/users/@me/buckets/$id/activate', 'activate bucket');
  }

  Future<void> deactivateMyBucket(String id) async {
    await request(
        'POST', '/api/users/@me/buckets/$id/deactivate', 'deactivate bucket');
  }

  // Storage transfers (a bot gets 403 from them all)

  /// Starts moving the user's files from one of their storages to another.
  /// Answers the transfer, queued; its STORAGE_TRANSFER_UPDATEs follow it. One
  /// whose files don't fit in its target is a [DuvetNotEnoughRoomException],
  /// and one while another runs a 409.
  Future<StorageTransfer> createMyTransfer(CreateTransferPayload data) async {
    final response = await request(
        'POST', '/api/users/@me/storage/transfers', 'create transfer',
        json: data.toJson(), timeout: _patient(slowAnswer));
    return StorageTransfer.fromJson(_decodeMap(response));
  }

  /// The user's latest 20 transfers, newest first.
  Future<List<StorageTransfer>> getMyTransfers() async {
    final response = await request(
        'GET', '/api/users/@me/storage/transfers', 'get transfers');
    return _decodeList(response, StorageTransfer.fromJson);
  }

  Future<StorageTransfer> getMyTransfer(String id) async {
    final response = await request(
        'GET', '/api/users/@me/storage/transfers/$id', 'get transfer');
    return StorageTransfer.fromJson(_decodeMap(response));
  }

  /// A page of a transfer's files, by attachment ID: [limit] of them (1 to
  /// 1000, 100 when left out) after [after], the last one's ID for the next
  /// page, and only those in [status] (a [StorageTransferFileStatus]) when
  /// it's given.
  Future<List<StorageTransferFile>> getMyTransferFiles(String id,
      {int? status, String? after, int? limit}) async {
    final response = await request('GET',
        '/api/users/@me/storage/transfers/$id/files', 'get transfer files',
        query: {'status': status, 'after': after, 'limit': limit});
    return _decodeList(response, StorageTransferFile.fromJson);
  }

  /// Stops a transfer after the file it's on; what moved stays in the target.
  /// One that ended is a 409.
  Future<void> cancelMyTransfer(String id) async {
    await request('POST', '/api/users/@me/storage/transfers/$id/cancel',
        'cancel transfer');
  }

  // Internal (staff only)

  Future<Map<String, dynamic>> updateUserFlagsBadges(String userId,
      {int? flags, int? badges}) async {
    final response = await request('PATCH',
        '/api/internal/users/$userId/flags-badges', 'update flags and badges',
        json: {
          if (flags != null) 'flags': flags,
          if (badges != null) 'badges': badges,
        });
    return _decodeMap(response);
  }

  // -------------------------------------------------------------------------
  // Developer: teams
  // -------------------------------------------------------------------------

  Future<Team> createTeam(String name) async {
    final response = await request(
        'POST', '/api/users/@me/teams', 'create team',
        json: {'name': name});
    return Team.fromJson(_decodeMap(response));
  }

  Future<List<Team>> listTeams() async {
    final response = await request('GET', '/api/users/@me/teams', 'list teams');
    return _decodeList(response, Team.fromJson);
  }

  Future<Team> updateTeam(String teamId, String name) async {
    final response = await request(
        'PATCH', '/api/users/@me/teams/$teamId', 'update team',
        json: {'name': name});
    return Team.fromJson(_decodeMap(response));
  }

  Future<void> deleteTeam(String teamId) async {
    await request('DELETE', '/api/users/@me/teams/$teamId', 'delete team');
  }

  /// Hands the team on to [userId], one of its members with a verified email,
  /// which only its owner may do. The new owner becomes an admin, and the old
  /// one stays one. Its members get TEAM_UPDATE.
  Future<Team> transferTeamOwnership(String teamId, String userId) async {
    final response = await request(
        'PUT', '/api/users/@me/teams/$teamId/owner', 'transfer team ownership',
        json: {'user_id': userId});
    return Team.fromJson(_decodeMap(response));
  }

  Future<List<TeamMember>> listTeamMembers(String teamId) async {
    final response = await request(
        'GET', '/api/users/@me/teams/$teamId/members', 'list team members');
    return _decodeList(response, TeamMember.fromJson);
  }

  Future<void> inviteToTeam(String teamId, String email) async {
    await request(
        'POST', '/api/users/@me/teams/$teamId/invites', 'invite to team',
        json: {'email': email});
  }

  Future<void> removeTeamMember(String teamId, String userId) async {
    await request('DELETE', '/api/users/@me/teams/$teamId/members/$userId',
        'remove team member');
  }

  // Team invites

  Future<List<TeamInvite>> listMyTeamInvites() async {
    final response = await request(
        'GET', '/api/users/@me/team-invites', 'list team invites');
    return _decodeList(response, TeamInvite.fromJson);
  }

  Future<void> acceptTeamInvite(String inviteId) async {
    await request('POST', '/api/users/@me/team-invites/$inviteId/accept',
        'accept team invite');
  }

  Future<void> declineTeamInvite(String inviteId) async {
    await request('POST', '/api/users/@me/team-invites/$inviteId/decline',
        'decline team invite');
  }

  // Applications

  Future<Application> createApplication(String teamId, String name,
      {String? description}) async {
    final response = await request('POST',
        '/api/users/@me/teams/$teamId/applications', 'create application',
        json: {
          'name': name,
          if (description != null) 'description': description,
        });
    return Application.fromJson(_decodeMap(response));
  }

  Future<List<Application>> listApplications(String teamId) async {
    final response = await request('GET',
        '/api/users/@me/teams/$teamId/applications', 'list applications');
    return _decodeList(response, Application.fromJson);
  }

  Future<Application> updateApplication(String teamId, String appId,
      {String? name, String? description, bool? public}) async {
    final response = await request(
        'PATCH',
        '/api/users/@me/teams/$teamId/applications/$appId',
        'update application',
        json: {
          if (name != null) 'name': name,
          if (description != null) 'description': description,
          if (public != null) 'public': public,
        });
    return Application.fromJson(_decodeMap(response));
  }

  Future<void> deleteApplication(String teamId, String appId) async {
    await request('DELETE', '/api/users/@me/teams/$teamId/applications/$appId',
        'delete application');
  }

  // Commands, which team members list and team admins (or the application's
  // bot) change. The API checks each one (a name of 1 to 32 lowercase
  // letters of any script, digits, - and _; its options' rules) and answers a
  // 400 with the reason.

  Future<List<ApplicationCommand>> listCommands(
      String teamId, String appId) async {
    final response = await request(
        'GET', _commands(teamId, appId), 'list application commands');
    return _decodeList(response, ApplicationCommand.fromJson);
  }

  Future<ApplicationCommand> getCommand(
      String teamId, String appId, String commandId) async {
    final response = await request('GET',
        '${_commands(teamId, appId)}/$commandId', 'get application command');
    return ApplicationCommand.fromJson(_decodeMap(response));
  }

  Future<ApplicationCommand> createCommand(
      String teamId, String appId, NewCommand command) async {
    final response = await request(
        'POST', _commands(teamId, appId), 'create application command',
        json: command.toJson());
    return ApplicationCommand.fromJson(_decodeMap(response));
  }

  /// Makes [commands] the application's commands, all of them: those left
  /// out are deleted, and an empty list deletes every one. All or none are
  /// saved.
  Future<List<ApplicationCommand>> overwriteCommands(
      String teamId, String appId, List<NewCommand> commands) async {
    final response = await request(
        'PUT', _commands(teamId, appId), 'overwrite application commands',
        json: [for (final c in commands) c.toJson()]);
    return _decodeList(response, ApplicationCommand.fromJson);
  }

  /// Changes what's given; [options] replaces the whole list.
  Future<ApplicationCommand> updateCommand(
      String teamId, String appId, String commandId,
      {String? name, String? description, List<CommandOption>? options}) async {
    final response = await request('PATCH',
        '${_commands(teamId, appId)}/$commandId', 'update application command',
        json: {
          if (name != null) 'name': name,
          if (description != null) 'description': description,
          if (options != null) 'options': [for (final o in options) o.toJson()],
        });
    return ApplicationCommand.fromJson(_decodeMap(response));
  }

  Future<void> deleteCommand(
      String teamId, String appId, String commandId) async {
    await request('DELETE', '${_commands(teamId, appId)}/$commandId',
        'delete application command');
  }

  static String _commands(String teamId, String appId) =>
      '/api/users/@me/teams/$teamId/applications/$appId/commands';

  // Bot

  /// Makes the application's bot; answers its token.
  Future<String> createBot(String teamId, String appId) async {
    final response = await request('POST',
        '/api/users/@me/teams/$teamId/applications/$appId/bot', 'create bot');
    return _decodeMap(response)['token'] as String;
  }

  /// Answers the bot's new token.
  Future<String> resetBotToken(String teamId, String appId) async {
    final response = await request(
        'POST',
        '/api/users/@me/teams/$teamId/applications/$appId/bot/reset-token',
        'reset bot token');
    return _decodeMap(response)['token'] as String;
  }

  Future<void> deleteBot(String teamId, String appId) async {
    await request('DELETE',
        '/api/users/@me/teams/$teamId/applications/$appId/bot', 'delete bot');
  }

  /// Updates the application's bot. [clearAlias] removes its alias.
  Future<Map<String, dynamic>> updateBot(
    String teamId,
    String appId, {
    String? username,
    String? alias,
    bool clearAlias = false,
    File? avatar,
    File? banner,
    bool removeAvatar = false,
    bool removeBanner = false,
  }) async {
    final response = await request('PATCH',
        '/api/users/@me/teams/$teamId/applications/$appId/bot', 'update bot',
        fields: {
          if (username != null && username.isNotEmpty) 'username': username,
          if (alias != null && alias.isNotEmpty)
            'alias': alias
          else if (clearAlias)
            'alias': '',
          if (removeAvatar) 'remove_avatar': 'true',
          if (removeBanner) 'remove_banner': 'true',
        },
        files: [
          if (avatar != null) await _filePart('avatar', avatar),
          if (banner != null) await _filePart('banner', banner),
        ]);
    return _decodeMap(response);
  }

  // Bot → space

  Future<BotUser> getBotUser(String userId) async {
    final response = await request('GET', '/api/users/$userId', 'get bot user');
    return BotUser.fromJson(_decodeMap(response));
  }

  Future<void> addBotToSpace(String spaceId, String botUserId) async {
    await request(
        'POST', '/api/spaces/$spaceId/bots/$botUserId', 'add bot to space');
  }

  Future<void> removeBotFromSpace(String spaceId, String botUserId) async {
    await request('DELETE', '/api/spaces/$spaceId/bots/$botUserId',
        'remove bot from space');
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  /// Sends a request to the API with the session's headers: [json] as its
  /// body, [bytes] as it is (`application/octet-stream`), or [fields] and
  /// [files] as a multipart form, where a list value repeats its field, and
  /// throws a [DuvetApiException] unless it succeeds: the refusals end-to-end
  /// encryption tells apart as its subtypes ([DuvetUpdateRequiredException]
  /// and the like). Unless [renew] is false, a 401 renews the session and
  /// sends it once more, as does a 401 to a request sent before a renewal
  /// that has finished since. [action] names it in errors.
  ///
  /// It fails with a [TimeoutException] when [timeout] ([requestTimeout]
  /// unless given) passes without progress; a form, or [bytes], waits longer
  /// for its answer once it's all sent, as the API stores its files first.
  /// [onProgress] gets the bytes of the body sent so far, and their total;
  /// completing [abortTrigger] cancels the request, which then fails with an
  /// [http.RequestAbortedException] at once, though the API may still do what
  /// it asks once all of it was sent. A [root] path is outside `/api` (see
  /// [ApiRouter.urlFromPath]).
  Future<http.Response> request(
    String method,
    String path,
    String action, {
    Map<String, dynamic>? query,
    bool root = false,
    Object? json,
    List<int>? bytes,
    Map<String, Object>? fields,
    List<FilePart>? files,
    bool renew = true,
    Duration? timeout,
    void Function(int sent, int total)? onProgress,
    Future<void>? abortTrigger,
  }) async {
    final url = router.urlFromPath(path, query: query, root: root);

    http.BaseRequest build() {
      final headers = {
        ...authHeaders,
        if (duvetClient case final name?) 'X-Duvet-Client': name,
      };
      if (fields != null || files != null) {
        final form = fields ?? const <String, Object>{};
        return http.MultipartRequest(method, url)
          ..headers.addAll(headers)
          ..fields.addAll({
            for (final MapEntry(:key, :value) in form.entries)
              if (value is! Iterable) key: '$value',
          })
          // A value repeated: parts without a file name, which the API reads
          // as values.
          ..files.addAll([
            for (final MapEntry(:key, :value) in form.entries)
              if (value is Iterable)
                for (final one in value)
                  http.MultipartFile.fromString(key, '$one'),
            for (final f in files ?? const <FilePart>[])
              http.MultipartFile.fromBytes(f.field, f.bytes,
                  filename: f.filename, contentType: _mediaTypeOf(f.filename)),
          ]);
      }
      final request = http.Request(method, url)..headers.addAll(headers);
      if (bytes != null) {
        request.headers['Content-Type'] = 'application/octet-stream';
        request.bodyBytes = bytes;
      } else if (json != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(json);
      }
      return request;
    }

    final upload = fields != null || files != null || bytes != null;
    Future<http.Response> sendOnce() {
      final request = build();
      return sendWithin(client, request,
          timeout: timeout ?? requestTimeout,
          answerTimeout: upload
              ? _patient(
                  _uploadStored(request.contentLength ?? 0, files?.length ?? 1))
              : null,
          abortTrigger: abortTrigger,
          onProgress: onProgress);
    }

    final sentWith = authHeaders['Authorization'];
    var response = await sendOnce();
    if (renew &&
        response.statusCode == 401 &&
        (authHeaders['Authorization'] != sentWith || await renewSession())) {
      response = await sendOnce();
    }
    _assertOk(response, action);
    return response;
  }

  Future<http.Response> _sendMessage(
    String path,
    String content, {
    String? nonce,
    MessageReference? messageReference,
    AllowedMentions? allowedMentions,
    List<File>? files,
    List<Embed>? embeds,
    String? stickerAttachmentId,
    String? defaultStickerId,
    void Function(int sent, int total)? onProgress,
    Future<void>? abortTrigger,
  }) async {
    assert(
        (stickerAttachmentId ?? '').isEmpty || (defaultStickerId ?? '').isEmpty,
        'a message has one sticker at most');
    if (files != null && files.isNotEmpty) {
      return request('POST', path, 'send message',
          fields: {
            'content': content,
            if (nonce != null && nonce.isNotEmpty) 'nonce': nonce,
            if (messageReference != null)
              'message_reference': jsonEncode(messageReference.toJson()),
            // A JSON string, as message_reference.
            if (allowedMentions != null)
              'allowed_mentions': jsonEncode(allowedMentions.toJson()),
            // One embed as JSON per field, as the API binds a form's.
            if (embeds != null && embeds.isNotEmpty)
              'embeds': [for (final e in embeds) jsonEncode(e.toJson())],
            if (stickerAttachmentId != null && stickerAttachmentId.isNotEmpty)
              'sticker_attachment_id': stickerAttachmentId,
            if (defaultStickerId != null && defaultStickerId.isNotEmpty)
              'default_sticker_id': defaultStickerId,
          },
          files: [
            for (final f in files) await _filePart('files', f),
          ],
          onProgress: onProgress,
          abortTrigger: abortTrigger);
    }
    return request('POST', path, 'send message',
        json: {
          'content': content,
          if (nonce != null) 'nonce': nonce,
          if (messageReference != null)
            'message_reference': messageReference.toJson(),
          if (allowedMentions != null)
            'allowed_mentions': allowedMentions.toJson(),
          if (embeds != null && embeds.isNotEmpty)
            'embeds': embeds.map((e) => e.toJson()).toList(),
          if (stickerAttachmentId != null && stickerAttachmentId.isNotEmpty)
            'sticker_attachment_id': stickerAttachmentId,
          if (defaultStickerId != null && defaultStickerId.isNotEmpty)
            'default_sticker_id': defaultStickerId,
        },
        onProgress: onProgress,
        abortTrigger: abortTrigger);
  }

  Future<http.Response> _sendVoiceNote(String path, List<int> audio,
      {String? nonce, required String format}) async {
    if (!_voiceNoteTypes.containsKey(format)) {
      throw ArgumentError.value(format, 'format',
          'a voice note is ${_voiceNoteTypes.keys.join(', ')}');
    }
    return request('POST', path, 'send voice note', fields: {
      'type': '${MessageType.voice.value}',
      if (nonce != null && nonce.isNotEmpty) 'nonce': nonce,
    }, files: [
      (field: 'files', bytes: audio, filename: '$_voiceNote.$format'),
    ]);
  }

  // Reads the file with async I/O so the event loop isn't blocked.
  Future<FilePart> _filePart(String field, File file) async => (
        field: field,
        bytes: await file.readAsBytes(),
        filename: _basename(file.path),
      );

  Map<String, dynamic> _decodeMap(http.Response response) =>
      jsonDecode(response.body) as Map<String, dynamic>;

  List<T> _decodeList<T>(
          http.Response response, T Function(Map<String, dynamic>) fromJson) =>
      (jsonDecode(response.body) as List<dynamic>? ?? [])
          .map((e) => fromJson(e as Map<String, dynamic>))
          .toList();

  /// throws a [DuvetAuthException] for 401/403 responses and a
  /// [DuvetApiException] for all other non-2xx responses, giving callers
  /// structured error types instead of a raw string Exception.
  void _assertOk(http.Response response, String action) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;

    if (response.statusCode == 401 || response.statusCode == 403) {
      throw DuvetAuthException(
        action: action,
        statusCode: response.statusCode,
        body: response.body,
        retryAfter: retryAfterOf(response.headers),
      );
    }

    throw _refusal(response, action);
  }
}

/// The refusals callers tell apart, by their status and the API's error, with
/// what each carries; any other a [DuvetApiException], as before.
DuvetApiException _refusal(http.Response response, String action) {
  final (status, reason, body) =
      (response.statusCode, response.reasonPhrase, response.body);
  final retryAfter = retryAfterOf(response.headers);
  // A body without what its error carries reads as any other.
  return switch ((status, _jsonObject(body))) {
    (426, final j) => DuvetUpdateRequiredException(
        action: action,
        statusCode: status,
        reasonPhrase: reason,
        body: body,
        retryAfter: retryAfter,
        client: _string(j?['client']),
        minimum: _string(j?['minimum'])),
    (503, {'error': 'encrypted conversations are paused'}) =>
      DuvetPausedException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter ?? const Duration(seconds: 60)),
    (
      409,
      {
        'error': 'stale message',
        'generation': final int generation,
        'epoch': final int epoch
      }
    ) =>
      DuvetStaleMessageException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          generation: generation,
          epoch: epoch),
    (
      409,
      {
        'error': 'another commit took this epoch',
        'generation': final int generation,
        'epoch': final int epoch
      }
    ) =>
      DuvetEpochTakenException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          generation: generation,
          epoch: epoch),
    (
      409,
      {'error': 'identity changed', 'identity_key': final String? identityKey}
    ) =>
      DuvetIdentityChangedException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          identityKey: identityKey),
    (
      409,
      {
        'error': 'device list changed',
        'device_list': final String deviceList,
        'version': final int version
      }
    ) =>
      DuvetDeviceListChangedException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          deviceList: deviceList,
          version: version),
    (422, {'error': 'commit refused', 'code': final String code}) =>
      DuvetCommitRefusedException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          code: code),
    // A deletion's: Go writes an empty list as null.
    (409, {'spaces': final Object? spaces, 'teams': final Object? teams}) =>
      DuvetAccountOwnsPlacesException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          spaces: _ownedPlaces(spaces),
          teams: _ownedPlaces(teams)),
    (409, {'conversations': final Object? conversations}) =>
      DuvetStatementsNeededException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          conversations: [
            if (conversations is List) ...conversations.whereType<String>()
          ]),
    (400, {'conversation_id': final String conversationId}) =>
      DuvetLeaveRefusedException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          conversationId: conversationId),
    (413, {'missing_bytes': final int missingBytes}) =>
      DuvetNotEnoughRoomException(
          action: action,
          statusCode: status,
          reasonPhrase: reason,
          body: body,
          retryAfter: retryAfter,
          missingBytes: missingBytes),
    _ => DuvetApiException(
        action: action,
        statusCode: status,
        reasonPhrase: reason,
        body: body,
        retryAfter: retryAfter),
  };
}

/// [body] as a JSON object, or null when it isn't one.
/// The Spaces or Teams a deletion's 409 lists, each an `{id, name}`.
List<OwnedPlace> _ownedPlaces(Object? places) => [
      if (places is List)
        for (final p in places)
          if (p case {'id': final String id, 'name': final String name})
            OwnedPlace(id: id, name: name)
    ];

Map<String, dynamic>? _jsonObject(String body) {
  try {
    final decoded = jsonDecode(body);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

String? _string(Object? value) => value is String ? value : null;

/// Which of the user's profile images [RestMethods.uploadProfileImage] sets.
enum ProfileImageKind { avatar, banner }
