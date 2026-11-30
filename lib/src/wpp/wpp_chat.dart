import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:drago_whatsapp_flutter/whatsapp_bot_platform_interface.dart';

class WppChat {
  WpClientInterface wpClient;
  WppChat(this.wpClient);

  /// File sends run one at a time: each one recognises its own message as the
  /// newest outgoing media in the chat, which two overlapping sends to the
  /// same chat would confuse.
  Future<void> _fileSendQueue = Future.value();
  static int _keySeq = 0;

  static String _uniqueKey(String prefix) =>
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}_${_keySeq++}';

  /// WhatsApp rejects a template with no buttons or more than three
  /// ("buttons_must_between_1_and_3_options"); say so before sending.
  static void _checkButtons(List<MessageButtons>? buttons, bool useTemplate) {
    final count = buttons?.length ?? 0;
    if ((useTemplate || count > 0) && (count < 1 || count > 3)) {
      throw WhatsappException(
        message: 'A message takes 1 to 3 buttons, got $count',
        exceptionType: WhatsappExceptionType.failedToSend,
      );
    }
  }

  /// [sendMessage] may throw errors if passed an invalid contact
  /// returns [Message] object if sent successfully
  /// add `replyMessageId` to quote message
  Future<Message?> sendTextMessage({
    required String phone,
    required String message,
    String? templateTitle,
    String? templateFooter,
    bool useTemplate = false,
    List<MessageButtons>? buttons,
    MessageId? replyMessageId,
  }) async {
    _checkButtons(buttons, useTemplate);
    await WppConnect.ensureReady(wpClient);
    String? replyText = replyMessageId?.serialized;
    String? buttonsText = buttons != null
        ? jsonEncode(buttons.map((e) => e.toJson()).toList())
        : null;
    // The result comes back as a JSON string of plain fields, never WPP's own
    // object: on Windows the value crosses through the DevTools protocol
    // (returnByValue), which drops a result it can't serialise and the send
    // then looked failed. The string is also kept on window in case the
    // bridge loses it, and a JS error comes back as its message instead of
    // an anonymous null.
    final resultKey = _uniqueKey('__wpp_text_result');
    dynamic raw;
    final source = '''(async function() {
        var out;
        try {
          var r = await window.WPP.chat.sendTextMessage(${phone.sendTargetParse}, ${message.jsParse}, {
            quotedMsg: ${replyText.jsParse},
            useTemplateButtons: ${useTemplate.jsParse},
            buttons:$buttonsText,
            title: ${templateTitle.jsParse},
            footer: ${templateFooter.jsParse}
          });
          var sendResult = r && r.sendMsgResult
            ? (r.sendMsgResult.messageSendResult != null ? String(r.sendMsgResult.messageSendResult) : null)
            : null;
          out = {ok: true, sendResult: sendResult, data: r ? {
            id: r.id != null ? String(r.id) : null,
            ack: typeof r.ack === 'number' ? r.ack : null,
            from: r.from != null ? String(r.from) : '',
            to: r.to != null ? String(r.to) : ''
          } : null};
        } catch (err) {
          out = {ok: false, error: err ? (err.message || String(err)) : 'Unknown error'};
        }
        out = JSON.stringify(out);
        // Kept a while for a bridge that lost the answer, then dropped by
        // the page itself (was one more round trip after every send).
        window['$resultKey'] = out;
        setTimeout(function() { delete window['$resultKey']; }, 120000);
        return out;
      })()''';

    raw = await _runSend(source, "sendTextMessage", resultKey);
    if (raw == null || raw.toString().isEmpty || raw == 'null') {
      // No answer is not a refusal: it may still go. A timeout, so callers
      // say "check the chat" instead of resending it twice.
      throw const WhatsappException(
        message: 'WhatsApp did not answer in time. It may still arrive -- '
            'check the chat before sending again.',
        details: 'sendTextMessage',
        exceptionType: WhatsappExceptionType.timeout,
      );
    }
    return _textSendResult(raw);
  }

  /// Reads [sendTextMessage]'s JSON reply: the message when WhatsApp took it,
  /// a [WhatsappException] carrying WhatsApp's own reason when it didn't.
  static Message? _textSendResult(dynamic raw) {
    dynamic parsed = raw;
    if (raw is String) {
      try {
        parsed = jsonDecode(raw);
      } catch (_) {
        return Message.parse(raw).firstOrNull;
      }
    }
    if (parsed is! Map) return Message.parse(parsed).firstOrNull;
    if (parsed['ok'] != true) {
      throw WhatsappException(
        message: parsed['error']?.toString() ?? 'Unknown error',
        exceptionType: WhatsappExceptionType.failedToSend,
      );
    }
    final sendResult = parsed['sendResult']?.toString();
    if (sendResult != null && sendResult.isNotEmpty && sendResult != 'OK') {
      throw WhatsappException(
        message: 'WhatsApp refused the message ($sendResult)',
        exceptionType: WhatsappExceptionType.failedToSend,
      );
    }
    return Message.parse(parsed['data']).firstOrNull;
  }

  static bool _isEmptyResult(dynamic raw) =>
      raw == null || raw.toString().isEmpty || raw == 'null';

  /// Runs a send script and returns its JSON answer, or null when none came.
  /// The answer is read back from `window[resultKey]` when the bridge lost
  /// it. A bridge error (page reloading mid-send, renderer gone) is not
  /// WhatsApp refusing: the message may already be out, so it is a timeout
  /// -- "check the chat" -- never a failure the app would resend.
  Future<dynamic> _runSend(
    String source,
    String methodName,
    String? resultKey, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    dynamic raw;
    try {
      // WPP's sends can hang on some WebView2 setups (the same
      // msgs.on('add') that file sends had to bypass): never wait forever.
      raw = await wpClient
          .evaluateJs(source, methodName: methodName)
          .timeout(timeout);
    } on TimeoutException {
      raw = null;
    } catch (e) {
      WhatsappLogger.log("$methodName bridge error: $e");
      raw = null;
    }
    if (_isEmptyResult(raw) && resultKey != null) {
      try {
        raw = await wpClient.evaluateJs(
          'window["$resultKey"]',
          tryPromise: false,
        );
      } catch (_) {
        raw = null;
      }
    }
    return raw;
  }

  /// Sends other than text and files ([sendContactCard], [sendLocationMessage],
  /// [forwardTextMessage], [sendCreatePollMessage], [sendCatalogMessage]):
  /// wa-js put back first when a reload dropped it, an answer of plain
  /// fields (WPP's own object is dropped by the Windows bridge, and a sent
  /// message then looked failed), and a timeout instead of a hang.
  Future<Message?> _sendSimple(String call, String methodName) async {
    await WppConnect.ensureReady(wpClient);
    final source = '''(async function() {
        var out;
        try {
          var r = await $call;
          var sendResult = r && r.sendMsgResult
            ? (r.sendMsgResult.messageSendResult != null ? String(r.sendMsgResult.messageSendResult) : null)
            : null;
          out = {ok: true, sendResult: sendResult, data: r ? {
            id: r.id != null ? String(r.id) : null,
            ack: typeof r.ack === 'number' ? r.ack : null,
            from: r.from != null ? String(r.from) : '',
            to: r.to != null ? String(r.to) : ''
          } : null};
        } catch (err) {
          out = {ok: false, error: err ? (err.message || String(err)) : 'Unknown error'};
        }
        return JSON.stringify(out);
      })()''';
    final raw = await _runSend(source, methodName, null);
    if (_isEmptyResult(raw)) {
      throw WhatsappException(
        message: 'WhatsApp did not answer in time. It may still arrive -- '
            'check the chat before sending again.',
        details: methodName,
        exceptionType: WhatsappExceptionType.timeout,
      );
    }
    return _textSendResult(raw);
  }

  ///send file messages using [sendFileMessage]
  /// returns [Message] object if sent successfully
  /// make sure to send fileType , we can also pass optional mimeType
  /// `replyMessageId` will send a quote message to the given messageId
  /// add `caption` to attach a text with the file
  ///
  /// `videoAsGif` sends a video the way WhatsApp sends a GIF: it plays by
  /// itself in the chat, in a loop, with no sound. WhatsApp has no GIF
  /// message of its own -- a `.gif` file goes as a still picture -- so the
  /// bytes must be a short MP4 (`fileType: WhatsappFileType.video`). Ignored
  /// for anything that is not a video.
  ///
  /// On Windows WebView2, this method bypasses WPP.chat.sendFileMessage
  /// and uses low-level WPP internals because the high-level API has
  /// an internal Promise that hangs due to chat.msgs.on('add') never firing.
  Future<Message?> sendFileMessage({
    required String phone,
    required WhatsappFileType fileType,
    required List<int> fileBytes,
    String? fileName,
    String? caption,
    String? mimetype,
    MessageId? replyMessageId,
    String? templateTitle,
    String? templateFooter,
    bool useTemplate = false,
    bool isViewOnce = false,
    bool audioAsPtt = false,
    bool videoAsGif = false,
    List<MessageButtons>? buttons,
    Duration timeout = const Duration(seconds: 120),
  }) {
    _checkButtons(buttons, useTemplate);
    final previous = _fileSendQueue;
    final done = Completer<void>();
    _fileSendQueue = done.future;
    return previous
        .then((_) => _sendFileMessageCleaned(
              phone: phone,
              fileType: fileType,
              fileBytes: fileBytes,
              fileName: fileName,
              caption: caption,
              mimetype: mimetype,
              replyMessageId: replyMessageId,
              templateTitle: templateTitle,
              templateFooter: templateFooter,
              useTemplate: useTemplate,
              isViewOnce: isViewOnce,
              audioAsPtt: audioAsPtt,
              videoAsGif: videoAsGif,
              buttons: buttons,
              timeout: timeout,
            ))
        .whenComplete(done.complete);
  }

  /// [_sendFileMessage], plus cleanup of the injected bytes when it fails
  /// BEFORE its own polling try (a chunk eval failing half way through a big
  /// video used to leave tens of MB on window).
  Future<Message?> _sendFileMessageCleaned({
    required String phone,
    required WhatsappFileType fileType,
    required List<int> fileBytes,
    String? fileName,
    String? caption,
    String? mimetype,
    MessageId? replyMessageId,
    String? templateTitle,
    String? templateFooter,
    bool useTemplate = false,
    bool isViewOnce = false,
    bool audioAsPtt = false,
    bool videoAsGif = false,
    List<MessageButtons>? buttons,
    required Duration timeout,
  }) async {
    try {
      return await _sendFileMessage(
        phone: phone,
        fileType: fileType,
        fileBytes: fileBytes,
        fileName: fileName,
        caption: caption,
        mimetype: mimetype,
        replyMessageId: replyMessageId,
        templateTitle: templateTitle,
        templateFooter: templateFooter,
        useTemplate: useTemplate,
        isViewOnce: isViewOnce,
        audioAsPtt: audioAsPtt,
        videoAsGif: videoAsGif,
        buttons: buttons,
        timeout: timeout,
      );
    } catch (_) {
      try {
        await wpClient.evaluateJs(
          "delete window.__wpp_byte_chunks; "
          "Object.keys(window).forEach(function(k) { "
          "if (k.indexOf('__wpp_file_blob') === 0) delete window[k]; });",
          tryPromise: false,
        );
      } catch (_) {}
      rethrow;
    }
  }

  Future<Message?> _sendFileMessage({
    required String phone,
    required WhatsappFileType fileType,
    required List<int> fileBytes,
    String? fileName,
    String? caption,
    String? mimetype,
    MessageId? replyMessageId,
    String? templateTitle,
    String? templateFooter,
    bool useTemplate = false,
    bool isViewOnce = false,
    bool audioAsPtt = false,
    bool videoAsGif = false,
    List<MessageButtons>? buttons,
    Duration timeout = const Duration(seconds: 120),
  }) async {
    await WppConnect.ensureReady(wpClient);
    // A byte view, not a copy, of what the caller passed.
    final Uint8List bytes =
        fileBytes is Uint8List ? fileBytes : Uint8List.fromList(fileBytes);
    String mimeType = mimetype ?? getMimeType(fileType, fileName, fileBytes);

    final fileSizeKB = (fileBytes.length / 1024).toStringAsFixed(1);
    WhatsappLogger.log(
      "sendFileMessage: fileName=$fileName, fileSize=${fileSizeKB}KB, "
      "mimeType=$mimeType, type=$fileType",
    );

    // Map MIME type prefix to WPP-compatible file type.
    // WPP expects: "image", "audio", "video", or "document".
    String mimePrefix = mimeType.split("/").first;
    String fileTypeName;
    switch (mimePrefix) {
      case "image":
        fileTypeName = "image";
        break;
      case "audio":
        fileTypeName = "audio";
        break;
      case "video":
        fileTypeName = "video";
        break;
      default:
        fileTypeName = "document";
        break;
    }

    String? replyTextId = replyMessageId?.serialized;
    String? buttonsText = buttons != null
        ? jsonEncode(buttons.map((e) => e.toJson()).toList())
        : null;

    // The file goes over in chunks, each base64-encoded from a view of the
    // bytes: the whole file was once encoded into one Dart string (a third
    // larger than the file) and then cut and copied again chunk by chunk.
    // Each chunk is decoded straight into bytes on the page.
    final blobKey = _uniqueKey('__wpp_file_blob');
    const int rawChunk = 1536 * 1024; // bytes per chunk; 2 MB of base64

    if (bytes.length > rawChunk) {
      final numChunks = (bytes.length / rawChunk).ceil();
      WhatsappLogger.log(
        "sendFileMessage: large file, injecting in $numChunks chunks",
      );

      // Initialize a byte array collector in JS
      await wpClient.evaluateJs(
        'window.__wpp_byte_chunks = [];',
        tryPromise: false,
      );

      for (int i = 0; i < bytes.length; i += rawChunk) {
        final end = i + rawChunk > bytes.length ? bytes.length : i + rawChunk;
        final chunk = base64Encode(Uint8List.sublistView(bytes, i, end));
        await wpClient.evaluateJs(
          '''(function() {
            var raw = atob(${jsonEncode(chunk)});
            var arr = new Uint8Array(raw.length);
            for (var j = 0; j < raw.length; j++) arr[j] = raw.charCodeAt(j);
            window.__wpp_byte_chunks.push(arr);
          })();''',
          tryPromise: false,
        );
      }

      WhatsappLogger.log("sendFileMessage: chunks injected, building File");

      // Build the final File from all binary chunks
      await wpClient.evaluateJs(
        '''(function() {
          var blob = new Blob(window.__wpp_byte_chunks, {type: ${mimeType.jsParse}});
          var fname = ${fileName.jsParse} || 'file';
          window['$blobKey'] = new File([blob], fname, {type: ${mimeType.jsParse}});
          delete window.__wpp_byte_chunks;
        })();''',
        tryPromise: false,
      );
    } else {
      // Small file: one evaluation, decoded straight into a byte array.
      await wpClient.evaluateJs(
        '''(function() {
          var raw = atob(${jsonEncode(base64Encode(bytes))});
          var arr = new Uint8Array(raw.length);
          for (var i = 0; i < raw.length; i++) arr[i] = raw.charCodeAt(i);
          var fname = ${fileName.jsParse} || 'file';
          window['$blobKey'] = new File([arr], fname, {type: ${mimeType.jsParse}});
        })();''',
        tryPromise: false,
      );
    }

    WhatsappLogger.log("sendFileMessage: Blob created, sending...");

    // Bypass WPP.chat.sendFileMessage and use low-level WPP internals.
    // The high-level API hangs because chat.msgs.on('add') never fires
    // on some Windows WebView2 setups. Instead we call the WPP internals
    // directly and poll for the sent message.
    final resultKey = _uniqueKey('__wpp_send_result');
    final jsTimeoutMs = timeout.inMilliseconds;

    // Awaited through the bridge like a text send, so the answer arrives the
    // moment it is ready (was a Dart poll every 1-3 s on top of a 1 s page
    // poll and a fixed 500 ms pause: 2.5 s at least for a tiny picture). The
    // answer is also kept on window, polled when the bridge loses it.
    String wrappedSource = '''(async function() {
      window['$resultKey'] = 'pending';
      setTimeout(function() { delete window['$resultKey']; }, $jsTimeoutMs + 120000);
      await (async function() {
        try {
          var fileObj = window['$blobKey'];
          var chatId = ${phone.sendTargetParse};
          var captionText = ${caption.jsParse};

          // Channels upload media differently; the high-level API handles it.
          if (chatId.endsWith('@newsletter')) {
            var nlResult = await window.WPP.chat.sendFileMessage(chatId, fileObj, {
              type: ${fileTypeName.jsParse},
              isGif: (${fileTypeName.jsParse} === 'video' && ${videoAsGif.jsParse}) || undefined,
              caption: captionText || undefined,
              filename: fileObj.name,
              createChat: false
            });
            window['$resultKey'] = JSON.stringify({ok: true, data: {
              id: nlResult && nlResult.id ? String(nlResult.id) : null,
              ack: nlResult && nlResult.ack != null ? nlResult.ack : 1
            }});
            return;
          }

          var chat = await window.WPP.chat.find(chatId);
          if (!chat) throw new Error('Chat not found');

          // Snapshot the messages already in the chat, so only a new one can
          // be taken for ours
          function msgModels() {
            return chat.msgs ? (chat.msgs.models || chat.msgs._models || []) : [];
          }
          var idsBefore = new Set(msgModels().map(function(m) {
            return m && m.id ? (m.id._serialized || String(m.id)) : null;
          }));

          var opaqueData = await window.WPP.whatsapp.OpaqueData.createFromData(fileObj, fileObj.type);

          var rawMediaOptions = {};
          var fileTypeName = ${fileTypeName.jsParse};
          if (fileTypeName === 'document') rawMediaOptions.asDocument = true;
          else if (fileTypeName === 'audio') rawMediaOptions.isPtt = ${audioAsPtt.jsParse};
          else if (fileTypeName === 'image') rawMediaOptions.maxDimension = 1600;
          // A video that plays as a GIF (wa-js sets the same flag for its
          // own `isGif` option).
          else if (fileTypeName === 'video' && ${videoAsGif.jsParse}) rawMediaOptions.isGif = true;

          // WhatsApp moved prepRawMedia out of WAWebMediaPrep (wa-js 4.7.1
          // binds it under whatsapp.functions); older wa-js keeps the old
          // place.
          var W = window.WPP.whatsapp;
          var prepRawMedia = (W.functions && W.functions.prepRawMedia) ||
            (W.MediaPrep && W.MediaPrep.prepRawMedia);
          if (typeof prepRawMedia !== 'function') {
            throw new Error('This WhatsApp Web needs a newer wa-js (prepRawMedia not found)');
          }
          var mediaPrep = prepRawMedia(opaqueData, rawMediaOptions);
          await mediaPrep.waitForPrep();

          // Build send options. No caption means none -- a document still
          // shows its file name; an image shouldn't get it as a caption.
          var sendOptions = {
            caption: captionText || undefined,
            filename: fileObj.name,
            footer: ${templateFooter.jsParse} || undefined,
            quotedMsg: ${replyTextId.jsParse} || undefined,
            isCaptionByUser: captionText != null,
            type: fileTypeName,
            isViewOnce: ${isViewOnce.jsParse} || undefined,
            useTemplateButtons: ${useTemplate.jsParse},
            buttons: $buttonsText,
            title: ${templateTitle.jsParse} || undefined,
            addEvenWhilePreparing: false
          };

          var sendResultPromise;
          if (mediaPrep.sendToChat.length === 1) {
            sendResultPromise = mediaPrep.sendToChat({ chat: chat, options: sendOptions });
          } else {
            sendResultPromise = mediaPrep.sendToChat(chat, sendOptions);
          }

          // Watch the send's own promise: a rejection or a non-OK result is
          // WhatsApp saying no, and must not wait out the whole timeout.
          var sendDone = false, sendValue = null, sendError = null;
          Promise.resolve(sendResultPromise).then(function(v) {
            sendDone = true;
            sendValue = v;
          }, function(e) {
            sendError = e ? (e.message || String(e)) : 'send failed';
          });
          function refusal(v) {
            var r = v && v.messageSendResult != null ? String(v.messageSendResult) : null;
            return r && r !== 'OK' ? r : null;
          }

          // Poll for the new outgoing message (replaces broken on('add') listener)
          var pollStart = Date.now();
          var maxPollMs = $jsTimeoutMs;
          var sentMsg = null;

          // Helper: find the latest outgoing media message in chat
          function findSentMsg() {
            var models = msgModels();
            for (var i = models.length - 1; i >= Math.max(0, models.length - 10); i--) {
              var m = models[i];
              if (!m || !m.id || idsBefore.has(m.id._serialized || String(m.id))) continue;
              if (m.id.fromMe && m.t && (m.t * 1000) > (pollStart - 5000)) {
                var mType = m.type || '';
                if (mType === 'image' || mType === 'ptt' || mType === 'audio' ||
                    mType === 'video' || mType === 'document' || mType === 'sticker') {
                  return m;
                }
              }
            }
            return null;
          }

          function buildMsgResult(m) {
            var msgId = m.id;
            return {
              id: msgId ? {fromMe: msgId.fromMe, remote: msgId.remote ? msgId.remote.toString() : '', id: msgId.id, _serialized: msgId._serialized || msgId.toString()} : null,
              ack: m.ack,
              from: m.from ? m.from.toString() : '',
              to: m.to ? m.to.toString() : '',
              sendMsgResult: {messageSendResult: 'OK'}
            };
          }

          function sendId(v) {
            var id = v && (v.id || (v.msg && v.msg.id));
            return id ? {_serialized: id._serialized || String(id)} : null;
          }

          // The message shows in the chat (ack 0, clock) as soon as the
          // upload starts; it is sent only when WhatsApp's server has it
          // (ack 1+) or the send's own promise says so. Taking the first
          // sight of it as "sent" reported uploads that later failed.
          while (Date.now() - pollStart < maxPollMs) {
            await new Promise(function(r) { setTimeout(r, 250); });
            if (sendError) throw new Error(sendError);
            sentMsg = findSentMsg() || sentMsg;
            if (sendDone) {
              var refused = refusal(sendValue);
              if (refused) throw new Error('WhatsApp refused the file (' + refused + ')');
              window['$resultKey'] = JSON.stringify({ok: true, data: sentMsg
                ? buildMsgResult(sentMsg)
                : {id: sendId(sendValue), ack: 1}});
              return;
            }
            if (sentMsg && typeof sentMsg.ack === 'number') {
              if (sentMsg.ack < 0) {
                window['$resultKey'] = JSON.stringify({ok: false, error: 'WhatsApp could not send the file (ack ' + sentMsg.ack + ')'});
                return;
              }
              if (sentMsg.ack >= 1) {
                window['$resultKey'] = JSON.stringify({ok: true, data: buildMsgResult(sentMsg)});
                return;
              }
            }
          }

          // No answer in time: it may still go (an upload on a slow line).
          window['$resultKey'] = JSON.stringify({ok: false, pending: true,
            error: sentMsg ? 'WhatsApp is still uploading the file'
                           : 'WhatsApp did not confirm the file in time'});

        } catch(err) {
          window['$resultKey'] = JSON.stringify({ok: false, error: err ? (err.message || String(err)) : 'Unknown error'});
        }
      })();
      return window['$resultKey'];
    })()''';

    final stopwatch = Stopwatch()..start();
    final limit = timeout + const Duration(seconds: 10);
    dynamic answer;
    var answered = false;
    final call = wpClient
        .evaluateJs(wrappedSource, methodName: "sendFileMessage")
        .then((v) => answer = v, onError: (Object e) {
      WhatsappLogger.log("sendFileMessage bridge error: $e");
      return null;
    }).whenComplete(() => answered = true);
    WhatsappLogger.log("sendFileMessage: send started");

    try {
      var missing = 0;
      while (stopwatch.elapsed < limit) {
        // The bridge's answer ends the wait at once; the window poll below
        // is only for a bridge that never answers.
        const poll = Duration(seconds: 2);
        await (answered
            ? Future.delayed(poll)
            : Future.any([call, Future.delayed(poll)]));
        dynamic check;
        if (answered && !_isEmptyResult(answer) && answer != 'pending') {
          check = answer;
        } else {
          if (!wpClient.isConnected()) break;
          try {
            check = await wpClient.evaluateJs(
              'window["$resultKey"]',
              tryPromise: false,
            );
          } catch (_) {
            check = null;
          }
          if (check == 'pending') {
            missing = 0;
            continue;
          }
          if (_isEmptyResult(check)) {
            // The marker is gone: the page reloaded under the send. Asked
            // twice, then given up -- no use polling a page that forgot it.
            if (++missing >= 2) break;
            continue;
          }
        }

        {
          dynamic parsed;
          try {
            parsed = check is String ? jsonDecode(check) : check;
          } catch (_) {
            parsed = check;
          }

          if (parsed is Map) {
            if (parsed['pending'] == true) break;
            if (parsed['ok'] == true) {
              WhatsappLogger.log(
                "sendFileMessage: sent successfully in "
                "${stopwatch.elapsed.inSeconds}s",
              );
              return Message.parse(parsed['data']).firstOrNull;
            } else {
              final errorMsg = parsed['error']?.toString() ?? 'Unknown error';
              WhatsappLogger.log("sendFileMessage: error - $errorMsg");
              throw WhatsappException(
                // Shown to the counter as the reason, so WhatsApp's words only.
                message: errorMsg,
                details: 'sendFileMessage',
                exceptionType: WhatsappExceptionType.failedToSend,
              );
            }
          }

          return Message.parse(parsed).firstOrNull;
        }
      }

      WhatsappLogger.log(
        "sendFileMessage: TIMEOUT after ${timeout.inSeconds}s",
      );
      throw WhatsappException(
        // The upload may still finish in WhatsApp: a timeout, not a failure,
        // so nobody resends blindly and the customer gets it twice.
        message: 'WhatsApp did not confirm the file in '
            '${timeout.inSeconds}s. It may still arrive -- check the chat '
            'before sending again.',
        details: 'sendFileMessage',
        exceptionType: WhatsappExceptionType.timeout,
      );
    } finally {
      try {
        await wpClient.evaluateJs(
          'delete window["$resultKey"]; delete window["$blobKey"];',
          tryPromise: false,
        );
      } catch (_) {
        // Cleanup only: never hide the send's own error.
      }
    }
  }

  Future<Message?> sendContactCard({
    required String phone,
    required String contactPhone,
    required String contactName,
  }) async {
    return _sendSimple(
        '''window.WPP.chat.sendVCardContactMessage(${phone.sendTargetParse}, {
            id: ${contactPhone.phoneParse},
            name: ${contactName.jsParse}
          })''', "sendContactCard");
  }

  ///send a locationMessage using [sendLocationMessage]
  Future<Message?> sendLocationMessage({
    required String phone,
    required String lat,
    required String long,
    String? name,
    String? address,
    String? url,
  }) async {
    return _sendSimple(
        '''window.WPP.chat.sendLocationMessage(${phone.sendTargetParse}, {
              lat: ${lat.jsParse},
              lng: ${long.jsParse},
              name: ${name.jsParse},
              address: ${address.jsParse},
              url: ${url.jsParse},
            })''', "sendLocationMessage");
  }

  ///Pass phone with correct format in [archive] , and
  ///archive = true to archive , and false to unarchive
  Future<void> archive({required String phone, bool archive = true}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.archive(${phone.phoneParse}, $archive);''',
      methodName: "Archive",
    );
  }

  /// check if the given Phone number is a valid phone number
  /// Returns false when the number has no WhatsApp account.
  Future<bool> isValidContact({required String phone}) async {
    final result = await wpClient.evaluateJs(
      '''(window.WPP.contact.queryWidExists || window.WPP.contact.queryExists)(${phone.phoneParse}).then(function(r) { return !!r; })''',
      methodName: "isValidContact",
    );
    return result == true;
  }

  /// to check if we [canMute] phone number
  Future<bool> canMute({required String phone}) async {
    final result = await wpClient.evaluateJs(
        '''window.WPP.chat.canMute(${phone.phoneParse});''',
        methodName: "CanMute");
    return result == true || result?.toString() == "true";
  }

  ///Mute a chat, you can use  expiration and use unix timestamp (seconds only)
  Future mute({
    required String phone,
    required int expirationUnixTimeStamp,
  }) async {
    if (!await canMute(phone: phone)) throw "Cannot Mute $phone";
    return await wpClient.evaluateJs(
        '''window.WPP.chat.mute(${phone.phoneParse},{expiration: $expirationUnixTimeStamp});''',
        methodName: "Mute");
  }

  /// Un mute chat
  Future unmute({required String phone}) async {
    return await wpClient.evaluateJs(
        '''window.WPP.chat.unmute(${phone.phoneParse});''',
        methodName: "unmute");
  }

  /// [clear] chat
  Future clear({
    required String phone,
    bool keepStarred = false,
  }) async =>
      await wpClient.evaluateJs(
          '''window.WPP.chat.clear(${phone.phoneParse},$keepStarred);''',
          methodName: "ClearChat");

  /// [delete] chat
  Future delete({
    required String phone,
  }) async =>
      await wpClient.evaluateJs(
          '''window.WPP.chat.delete(${phone.phoneParse});''',
          methodName: "DeleteChat");

  ///Get timestamp of last seen using [getLastSeen]
  /// return either a timestamp or 0 if last seen off
  Future<int?> getLastSeen({required String phone}) async {
    var lastSeen = await wpClient.evaluateJs(
        '''window.WPP.chat.getLastSeen(${phone.phoneParse});''',
        methodName: "GetLastSeen");
    if (lastSeen.runtimeType == bool) return lastSeen ? 1 : 0;
    if (lastSeen.runtimeType == int) return lastSeen;
    return null;
  }

  /// get all Chats using [getChats], as plain maps: `id`, `name`, `isGroup`,
  /// `isNewsletter`, `unreadCount`, `timestamp`, `archived`, `pinned`.
  /// (WhatsApp's own chat objects can't cross to Dart; they arrived as null.)
  Future getChats({
    bool onlyUser = false,
    bool onlyGroups = false,
  }) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.list({
            onlyUsers: ${onlyUser.jsParse},
            onlyGroups: ${onlyGroups.jsParse}
         }).then(function(chats) { return chats.map(function(c) {
          return {
            id: c.id && c.id._serialized ? c.id._serialized : String(c.id),
            name: c.name || (c.groupMetadata && c.groupMetadata.subject) || c.formattedTitle || (c.contact && (c.contact.name || c.contact.pushname)) || '',
            isGroup: !!c.isGroup,
            isNewsletter: !!c.isNewsletter,
            unreadCount: c.unreadCount || 0,
            timestamp: c.t || 0,
            archived: !!c.archive,
            pinned: !!c.pin
          };
        }); })''',
      methodName: "GetChats",
      forceJsonParseResult: true,
    );
  }

  ///Mark a chat as read and send SEEN event
  Future markAsSeen({required String phone}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.markIsRead(${phone.phoneParse});''',
      methodName: "MarkIsRead",
    );
  }

  Future markIsComposing({required String phone, int timeout = 5000}) async {
    await wpClient.evaluateJs(
      '''window.WPP.chat.markIsComposing(${phone.phoneParse});''',
      methodName: "markIsComposing",
    );

    // Wait for the timeout period.
    await Future.delayed(Duration(milliseconds: timeout));

    // Mark the chat as paused.
    await wpClient.evaluateJs(
      '''window.WPP.chat.markIsPaused(${phone.phoneParse});''',
      methodName: "markIsPaused",
    );
  }

  Future markIsRecording({required String phone, int timeout = 5000}) async {
    await wpClient.evaluateJs(
      '''window.WPP.chat.markIsRecording(${phone.phoneParse});''',
      methodName: "markIsRecording",
    );

    // Wait for the timeout period.
    await Future.delayed(Duration(milliseconds: timeout));

    // Mark the chat as paused.
    await wpClient.evaluateJs(
      '''window.WPP.chat.markIsPaused(${phone.phoneParse});''',
      methodName: "markIsPaused",
    );
  }

  ///Mark a chat as unread
  Future markAsUnread({required String phone}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.markIsUnread(${phone.phoneParse});''',
      methodName: "MarkIsUnread",
    );
  }

  ///pin/unpin to chat
  Future pin({required String phone, bool pin = true}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.pin(${phone.phoneParse},$pin);''',
      methodName: "pin",
    );
  }

  /// Delete message
  /// Set revoke: true if you want to delete for everyone in group chat
  Future deleteMessage({
    required String phone,
    required String messageId,
    bool deleteMediaInDevice = false,
    bool revoke = false,
  }) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.deleteMessage(${phone.phoneParse},${messageId.jsParse}, $deleteMediaInDevice, $revoke);''',
      methodName: "deleteMessage",
    );
  }

  /// Clears a sent message off this account only (the customer keeps it), so
  /// a bulk send does not fill the chat list. A chat that holds nothing but
  /// this message is deleted; a chat with earlier history keeps it and loses
  /// only this message. Waits up to [wait] for WhatsApp's server to take the
  /// message first -- deleting before that can cancel the send.
  ///
  /// Returns `chat`, `message`, `pending` (server never took it, nothing
  /// deleted) or `missing` (no longer loaded).
  Future<String> deleteSentForMe({
    required MessageId messageId,
    Duration wait = const Duration(seconds: 15),
  }) async {
    final result = await wpClient.evaluateJs(
      '''(async function() {
        var msg = await window.WPP.chat.getMessageById(${messageId.serialized.jsParse});
        if (!msg) return 'missing';
        var tries = ${(wait.inMilliseconds / 500).ceil()};
        while ((msg.ack == null || msg.ack < 1) && tries-- > 0) {
          await new Promise(function(r) { setTimeout(r, 500); });
        }
        if (msg.ack == null || msg.ack < 1) return 'pending';
        var remote = msg.id.remote;
        var chatId = remote && remote._serialized ? remote._serialized : String(remote);
        var msgs = await window.WPP.chat.getMessages(chatId, {count: 20});
        var real = (msgs || []).filter(function(m) {
          return !m.isNotification && !/notification|e2e|gp2|protocol/.test(String(m.type || ''));
        });
        if (real.length <= 1) {
          await window.WPP.chat.delete(chatId);
          return 'chat';
        }
        await window.WPP.chat.deleteMessage(chatId, ${messageId.serialized.jsParse}, true, false);
        return 'message';
      })()''',
      methodName: "deleteSentForMe",
    );
    return result?.toString() ?? 'missing';
  }

  /// Person chats this account only ever sent to: every loaded message is
  /// ours, none is a document (bills, statements), and the chat is not
  /// pinned or archived. The usual leftovers of a bulk send. Returns the
  /// chat ids, for [deleteChats].
  Future<List<String>> listOneWayChats({int maxChats = 2000}) async {
    final result = await wpClient.evaluateJs(
      '''(async function() {
        var chats = await window.WPP.chat.list({onlyUsers: true, count: $maxChats});
        var out = [];
        for (var i = 0; i < chats.length; i++) {
          var c = chats[i];
          if (c.pin || c.archive) continue;
          var id = c.id && c.id._serialized ? c.id._serialized : String(c.id);
          var msgs = (await window.WPP.chat.getMessages(id, {count: 30})) || [];
          var real = msgs.filter(function(m) {
            return !m.isNotification && !/notification|e2e|gp2|protocol/.test(String(m.type || ''));
          });
          if (!real.length) continue;
          var oneWay = real.every(function(m) {
            var mine = m.id ? m.id.fromMe : m.fromMe;
            return mine && m.type !== 'document';
          });
          if (oneWay) out.push(id);
        }
        return JSON.stringify(out);
      })()''',
      methodName: "listOneWayChats",
    );
    if (result == null) return const [];
    final decoded = result is String ? jsonDecode(result) : result;
    return [for (final id in decoded as List) id.toString()];
  }

  /// Deletes chats from this account only; returns how many went.
  Future<int> deleteChats(List<String> chatIds) async {
    var done = 0;
    for (final id in chatIds) {
      try {
        await wpClient.evaluateJs(
          '''window.WPP.chat.delete(${id.jsParse});''',
          methodName: "deleteChat",
        );
        done++;
      } catch (_) {}
    }
    return done;
  }

  /// Download the base64 of a media message
  Future<Map<String, dynamic>?> downloadMedia({
    required MessageId messageId,
  }) async {
    String mediaSerialized = messageId.serialized;
    String? base64 = await wpClient.evaluateJs(
      '''window.WPP.chat.downloadMedia(${mediaSerialized.jsParse}).then(window.WPP.util.blobToBase64);''',
      methodName: "downloadMedia",
    );
    if (base64 == null) return null;
    return base64ToMap(base64);
  }

  /// Fetch messages from a chat
  Future getMessages({required String phone, int count = -1}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.getMessages(${phone.phoneParse},{count: $count,});''',
      methodName: "getMessages",
      forceJsonParseResult: true,
    );
  }

  /// Send a create poll message , Note: This only works for groups
  Future<Message?> sendCreatePollMessage(
      {required String phone,
      required String pollName,
      required List<String> pollOptions}) async {
    return _sendSimple(
      '''window.WPP.chat.sendCreatePollMessage(${phone.phoneParse},${pollName.jsParse},${pollOptions.jsParse})''',
      "sendCreatePollMessage",
    );
  }

  /// [rejectCall] will reject incoming call
  Future<bool> rejectCall({String? callId}) async {
    var result = await wpClient.evaluateJs(
      '''window.WPP.call.rejectCall(${callId.jsParse});''',
      methodName: "RejectCallResult",
    );
    return result == true || result?.toString() == "true";
  }

  /// Emoji list: https://unicode.org/emoji/charts/full-emoji-list.html
  /// To remove reaction, set [emoji] to null
  Future sendReactionToMessage({
    required MessageId messageId,
    String? emoji,
  }) async {
    String? serialized = messageId.serialized;
    return await wpClient.evaluateJs(
      '''window.WPP.chat.sendReactionToMessage(${serialized.jsParse}, ${emoji != null ? emoji.jsParse : false});''',
      methodName: "sendReactionToMessage",
    );
  }

  /// [forwardTextMessage] may throw errors if passed an invalid contact
  /// or if this method completed without any issue , then probably message sent successfully
  Future<Message?> forwardTextMessage({
    required String phone,
    required MessageId messageId,
    bool displayCaptionText = false,
    bool multicast = false,
  }) async {
    String? serialized = messageId.serialized;
    return _sendSimple(
        '''window.WPP.chat.forwardMessage(${phone.sendTargetParse}, ${serialized.jsParse}, {
            displayCaptionText: $displayCaptionText,
            multicast: $multicast,
          })''', "forwardMessage");
  }

  /// Edit a message you sent
  Future<Message?> editMessage({
    required MessageId messageId,
    required String newMessage,
  }) async {
    var result = await wpClient.evaluateJs(
      '''window.WPP.chat.editMessage(${messageId.serialized.jsParse}, ${newMessage.jsParse});''',
      methodName: "editMessage",
    );
    return Message.parse(result).firstOrNull;
  }

  /// Pin a message in a chat
  Future pinMessage({
    required MessageId messageId,
    int? durationInSeconds,
  }) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.pinMsg(${messageId.serialized.jsParse}, {
        duration: ${durationInSeconds ?? 86400}
      });''',
      methodName: "pinMessage",
    );
  }

  /// Unpin a message in a chat
  Future unpinMessage({required MessageId messageId}) async {
    return await wpClient.evaluateJs(
      '''window.WPP.chat.unpinMsg(${messageId.serialized.jsParse});''',
      methodName: "unpinMessage",
    );
  }

  /// Sends the WhatsApp Business catalog of [catalogOwner] (usually this
  /// account's own number) to [phone] -- a contact, a group id or a channel id.
  /// [jpegThumbnail] is a `data:image/jpeg;base64,...` preview.
  Future<Message?> sendCatalogMessage({
    required String phone,
    required String catalogOwner,
    String? title,
    String? description,
    String? textMessage,
    String? jpegThumbnail,
  }) async {
    return _sendSimple(
      '''window.WPP.chat.sendCatalogMessage(${phone.sendTargetParse}, ${catalogOwner.phoneParse}, {
            title: ${title.jsParse} || undefined,
            description: ${description.jsParse} || undefined,
            textMessage: ${textMessage.jsParse} || undefined,
            jpegThumbnail: ${jpegThumbnail.jsParse} || undefined
          })''',
      "sendCatalogMessage",
    );
  }

  /// Current delivery state of a sent message, see [MessageAck]. Null when
  /// the message is no longer loaded.
  Future<int?> getMessageAck({required MessageId messageId}) async {
    final result = await wpClient.evaluateJs(
      '''window.WPP.chat.getMessageById(${messageId.serialized.jsParse}).then(function(m) { return m ? m.ack : null; }).catch(function() { return null; })''',
      methodName: "getMessageAck",
    );
    return result is num ? result.toInt() : int.tryParse('$result');
  }
}
