import 'dart:async';
import 'package:drago_whatsapp_flutter/whatsapp_bot_platform_interface.dart';

class WppEvents {
  WpClientInterface wpClient;
  WppEvents(this.wpClient);

  // To get update of all Connections
  final StreamController<ConnectionEvent> connectionEventStreamController =
      StreamController.broadcast();

  // To get update of QrCode
  final StreamController<QrCodeImage> qrCodeStreamController =
      StreamController.broadcast();

  /// call init() once on a page
  /// to add eventListeners
  Future<void> init() async {
    await wpClient.initializeEventListener(_onNewEvent);
  }

  /// Closes both streams; call once the client is gone.
  Future<void> dispose() async {
    await connectionEventStreamController.close();
    await qrCodeStreamController.close();
  }

  void _onNewEvent(String eventName, dynamic eventData) {
    switch (eventName) {
      case "connectionEvent":
        _onConnectionEvent(eventData);
        break;
      case "qrCodeEvent":
        _onQrCodeEvent(eventData);
        break;
    }
  }

  void _onQrCodeEvent(dynamic eventData) {
    if (eventData is Map) {
      WhatsappLogger.log("QR Code change detected.");
      final qrCode = QrCodeImage(
        base64Image: eventData['base64Image'],
        urlCode: eventData['urlCode'],
      );
      if (!qrCodeStreamController.isClosed) qrCodeStreamController.add(qrCode);
    }
  }

  void _onConnectionEvent(dynamic event) {
    ConnectionEvent? connectionEvent;

    // Check if it's already a ConnectionEvent name (from manual emission)
    for (var value in ConnectionEvent.values) {
      if (value.name == event) {
        connectionEvent = value;
        break;
      }
    }

    if (connectionEvent == null) {
      if (event == WhatsappEvent.connauthenticated) {
        connectionEvent = ConnectionEvent.authenticated;
      } else if (event == WhatsappEvent.connlogout) {
        connectionEvent = ConnectionEvent.logout;
      } else if (event == WhatsappEvent.connauthcodechange) {
        connectionEvent = ConnectionEvent.authCodeChange;
      } else if (event == WhatsappEvent.connmainloaded) {
        connectionEvent = ConnectionEvent.connecting;
      } else if (event == WhatsappEvent.connmainready) {
        connectionEvent = ConnectionEvent.connected;
      } else if (event == WhatsappEvent.connrequireauth) {
        connectionEvent = ConnectionEvent.requireAuth;
      } else {
        // Fallback for suffixes or other strings
        switch (event) {
          case "authenticated":
            connectionEvent = ConnectionEvent.authenticated;
            break;
          case "logout":
            connectionEvent = ConnectionEvent.logout;
            break;
          case "auth_code_change":
            connectionEvent = ConnectionEvent.authCodeChange;
            break;
          case "main_loaded":
            connectionEvent = ConnectionEvent.connecting;
            break;
          case "main_ready":
            connectionEvent = ConnectionEvent.connected;
            break;
          case "require_auth":
            connectionEvent = ConnectionEvent.requireAuth;
            break;
          case "disconnected":
            connectionEvent = ConnectionEvent.disconnected;
            break;
          case "connected":
            connectionEvent = ConnectionEvent.connected;
            break;
          default:
            WhatsappLogger.log("Unknown Event : $event");
        }
      }
    }

    if (connectionEvent == null) return;
    emit(connectionEvent);
  }

  ConnectionEvent? _last;

  /// Every connection event goes out here. A logout or connected that only
  /// repeats the last event is dropped: wa-js's own conn.logout and the
  /// link check (or an explicit logout) both report the same unlink, and
  /// conn.main_ready and the link check the same return -- apps showed
  /// "logged out" twice and restarted things twice.
  void emit(ConnectionEvent event) {
    if (connectionEventStreamController.isClosed) return;
    if (event == _last &&
        (event == ConnectionEvent.logout ||
            event == ConnectionEvent.connected)) {
      return;
    }
    _last = event;
    connectionEventStreamController.add(event);
  }
}
