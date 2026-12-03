import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../config/theme.dart';
import '../models/event.dart';
import '../models/order.dart';
import '../models/attendee.dart';
import '../models/ticket.dart';
import '../services/api_service.dart';
import '../services/storage_service.dart';
import '../widgets/bnb_countdown_badge.dart';
import '../widgets/bnb_expired_view.dart';
import '../widgets/bnb_qr_container.dart';
import 'payment_success_screen.dart';

class BnbPaymentScreen extends StatefulWidget {
  final Event event;
  final TicketTier selectedTier;
  final BnbQrResponse bnbResponse;
  final List<AttendeeInput> attendees;
  final ApiService? apiService;
  final StorageService? storageService;
  final int? initialSecondsRemaining;

  const BnbPaymentScreen({
    super.key,
    required this.event,
    required this.selectedTier,
    required this.bnbResponse,
    required this.attendees,
    this.apiService,
    this.storageService,
    this.initialSecondsRemaining,
  });

  @override
  State<BnbPaymentScreen> createState() => _BnbPaymentScreenState();
}

class _BnbPaymentScreenState extends State<BnbPaymentScreen> {
  late final ApiService _apiService;
  late final StorageService _storageService;
  late BnbQrResponse _activeBnbResponse;

  Uint8List? _qrBytes;
  bool _isChecking = false;
  bool _isExpired = false;
  bool _paymentCompleted = false;
  bool _isDisposed = false;
  bool _qrDecodeFailed = false;
  bool _retryFailed = false;
  String? _retryErrorMessage;
  bool _isRetryingQr = false;
  int _consecutivePollFailures = 0;
  Timer? _pollingTimer;
  Timer? _countdownTimer;
  late int _secondsRemaining;

  @override
  void initState() {
    super.initState();
    _apiService = widget.apiService ?? ApiService();
    _storageService = widget.storageService ?? StorageService();
    _activeBnbResponse = widget.bnbResponse;
    _secondsRemaining =
        widget.initialSecondsRemaining ?? _activeBnbResponse.resolveRemainingSeconds();
    _decodeQrBase64();
    if (_secondsRemaining <= 0) {
      _isExpired = true;
    } else if (!_qrDecodeFailed) {
      _startCountdown();
    }
    if (!_qrDecodeFailed) {
      _startAutoPolling();
    }
  }

  void _cancelOrderIfValid(BnbQrResponse order) {
    if (order.orderId.trim().isNotEmpty) {
      unawaited(
        _apiService.cancelOrder(
          order.orderId,
          orderToken: order.orderToken,
        ),
      );
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _pollingTimer?.cancel();
    _pollingTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _consecutivePollFailures = 0;
    if (!_paymentCompleted && !_isExpired) {
      _cancelOrderIfValid(_activeBnbResponse);
    }
    super.dispose();
  }

  void _decodeQrBase64() {
    try {
      String cleanBase64 = _activeBnbResponse.qrBase64.trim();
      if (cleanBase64.contains(',')) {
        cleanBase64 = cleanBase64.split(',').last;
      }
      final decoded = base64Decode(cleanBase64);
      if (mounted) {
        setState(() {
          _qrBytes = decoded;
          _qrDecodeFailed = false;
          _retryFailed = false;
        });
      } else {
        _qrBytes = decoded;
        _qrDecodeFailed = false;
        _retryFailed = false;
      }
    } catch (e) {
      debugPrint('Error al decodificar Base64 de QR BNB: $e');
      if (mounted) {
        setState(() {
          _qrBytes = null;
          _qrDecodeFailed = true;
        });
      } else {
        _qrBytes = null;
        _qrDecodeFailed = true;
      }
    }
  }

  @visibleForTesting
  BnbQrResponse get activeBnbResponseForTest => _activeBnbResponse;

  @visibleForTesting
  int get secondsRemainingForTest => _secondsRemaining;

  @visibleForTesting
  Future<void> regenerateQrForTest({bool simulateRelease = false}) =>
      _regenerateQr(enforceAssert: !simulateRelease);

  @visibleForTesting
  Uint8List? get qrBytesForTest => _qrBytes;

  @visibleForTesting
  bool get isQrDecodeFailedForTest => _qrDecodeFailed;

  @visibleForTesting
  bool get isRetryFailedForTest => _retryFailed;

  @visibleForTesting
  bool get hasActivePollingTimerForTest => _pollingTimer?.isActive ?? false;

  @visibleForTesting
  bool get hasActiveCountdownTimerForTest => _countdownTimer?.isActive ?? false;

  /// Regenera el código QR solicitando **siempre** una nueva orden en el backend
  /// mediante `ApiService.generateBnbQr`.
  ///
  /// `widget.bnbResponse.qrBase64` se utiliza únicamente en la decodificación inicial
  /// y se ignora tras el primer decode; nunca existe un fallback local sin backend.
  Future<void> _regenerateQr({bool enforceAssert = true}) async {
    if (_isRetryingQr || _isDisposed) return;

    if (enforceAssert) {
      assert(
        widget.attendees.isNotEmpty,
        'No se puede regenerar el QR sin asistentes; el flujo de Checkout siempre los provee.',
      );
    }

    if (widget.attendees.isEmpty) {
      const errorMsg = 'No se pudo regenerar el pago. Volvé a iniciar la compra.';
      if (mounted) {
        setState(() {
          _isRetryingQr = false;
          _retryFailed = true;
          _retryErrorMessage = errorMsg;
        });
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(errorMsg),
            backgroundColor: AppColors.error,
          ),
        );
      } else {
        _isRetryingQr = false;
        _retryFailed = true;
        _retryErrorMessage = errorMsg;
      }
      throw StateError(
        'No se puede regenerar el QR sin asistentes; el flujo de Checkout siempre los provee.',
      );
    }

    if (mounted) {
      setState(() {
        _qrBytes = null;
        _isRetryingQr = true;
        _retryFailed = false;
        _retryErrorMessage = null;
      });
    } else {
      _qrBytes = null;
      _isRetryingQr = true;
      _retryFailed = false;
      _retryErrorMessage = null;
    }

    try {
      final regenerated = await _apiService.generateBnbQr(
        eventId: widget.event.id,
        buyerName: widget.attendees.first.name,
        tier: widget.selectedTier.name,
        attendees: widget.attendees,
      );

      if (!mounted || _isDisposed) {
        _cancelOrderIfValid(regenerated);
        _isRetryingQr = false;
        return;
      }

      late final Uint8List decoded;
      try {
        String cleanBase64 = regenerated.qrBase64.trim();
        if (cleanBase64.contains(',')) {
          cleanBase64 = cleanBase64.split(',').last;
        }
        if (cleanBase64.isEmpty) {
          throw const FormatException('QR Base64 vacío');
        }
        decoded = base64Decode(cleanBase64);
      } catch (_) {
        _cancelOrderIfValid(regenerated);
        rethrow;
      }

      // Cancelar timers previos de la orden anterior antes de activar la nueva orden.
      _countdownTimer?.cancel();
      _countdownTimer = null;
      _pollingTimer?.cancel();
      _pollingTimer = null;

      // Cancelar la orden previa pendiente antes de reemplazarla por la nueva orden regenerada.
      final previousOrder = _activeBnbResponse;
      if (!_paymentCompleted &&
          !_isExpired &&
          previousOrder.orderId.trim() != regenerated.orderId.trim()) {
        _cancelOrderIfValid(previousOrder);
      }

      final nextSeconds = regenerated.resolveRemainingSeconds();
      final nextExpired = nextSeconds <= 0;

      if (mounted) {
        setState(() {
          _activeBnbResponse = regenerated;
          _secondsRemaining = nextSeconds;
          _isExpired = nextExpired;
          _consecutivePollFailures = 0;
          _qrBytes = decoded;
          _qrDecodeFailed = false;
          _retryFailed = false;
          _retryErrorMessage = null;
          _isRetryingQr = false;
        });
      } else {
        _activeBnbResponse = regenerated;
        _secondsRemaining = nextSeconds;
        _isExpired = nextExpired;
        _consecutivePollFailures = 0;
        _qrBytes = decoded;
        _qrDecodeFailed = false;
        _retryFailed = false;
        _retryErrorMessage = null;
        _isRetryingQr = false;
      }

      if (kDebugMode) {
        debugPrint(
          'BNB QR regenerado: orderId=${_activeBnbResponse.orderId}, secondsRemaining=$_secondsRemaining',
        );
      }

      if (mounted && !_isExpired) {
        _startCountdown();
        _startAutoPolling();
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error al reintentar regenerar/decodificar Base64 de QR BNB: $e');
      }
      if (mounted) {
        setState(() {
          _qrBytes = null;
          _qrDecodeFailed = true;
          _retryFailed = true;
          _retryErrorMessage = null;
          _isRetryingQr = false;
        });
      } else {
        _qrBytes = null;
        _qrDecodeFailed = true;
        _retryFailed = true;
        _retryErrorMessage = null;
        _isRetryingQr = false;
      }
    }
  }

  void _startCountdown() {
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_secondsRemaining > 0) {
        setState(() => _secondsRemaining--);
        if (_secondsRemaining <= 0) {
          _handleExpired();
        }
      } else {
        _handleExpired();
      }
    });
  }

  void _handleExpired() {
    _pollingTimer?.cancel();
    _pollingTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    if (mounted && !_isExpired) {
      setState(() {
        _isExpired = true;
      });
    }
  }

  void _startAutoPolling() {
    // Sondeo suave cada 4 segundos
    _pollingTimer = Timer.periodic(const Duration(seconds: 4), (timer) {
      if (_secondsRemaining <= 0 || _qrBytes == null || _isExpired || _qrDecodeFailed) {
        return;
      }
      _verifyPayment(isManual: false);
    });
  }

  String get _formattedTimeRemaining {
    final minutes = (_secondsRemaining ~/ 60).toString().padLeft(2, '0');
    final seconds = (_secondsRemaining % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Future<void> _verifyPayment({bool isManual = true}) async {
    if (_isChecking || _isExpired) return;

    if (mounted) {
      setState(() {
        _isChecking = true;
      });
    } else {
      _isChecking = true;
    }

    try {
      final statusResp = await _apiService.checkBnbStatus(
        orderId: _activeBnbResponse.orderId,
        qrId: _activeBnbResponse.qrId,
      );

      if (_consecutivePollFailures > 0) {
        if (mounted) {
          setState(() {
            _consecutivePollFailures = 0;
          });
        } else {
          _consecutivePollFailures = 0;
        }
      }

      if (statusResp.status == PaymentVerificationStatus.completed) {
        // Marcar el pago como completado apenas el backend lo confirma para evitar
        // que dispose() intente cancelar una orden pagada ante error de guardado o desmontaje.
        _paymentCompleted = true;

        final attendeesRaw = statusResp.attendeesRaw;
        bool isIncomplete = false;

        if (attendeesRaw == null || attendeesRaw.length < widget.attendees.length) {
          isIncomplete = true;
        } else {
          for (int i = 0; i < widget.attendees.length; i++) {
            final raw = attendeesRaw[i];
            if (raw == null || raw is! Map<String, dynamic>) {
              isIncomplete = true;
              break;
            }
            final id = raw['id']?.toString().trim();
            final qrCode = (raw['productP'] ?? raw['qrCode'])?.toString().trim();
            if (id == null || id.isEmpty || qrCode == null || qrCode.isEmpty || id.startsWith('TKT-') || qrCode.startsWith('VALID-')) {
              isIncomplete = true;
              break;
            }
          }
        }

        if (isIncomplete || attendeesRaw == null) {
          _pollingTimer?.cancel();
          _pollingTimer = null;
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'El pago fue acreditado pero las entradas aún se están procesando (Orden: ${_activeBnbResponse.orderId}). Por favor reintentá en unos momentos o contactá a soporte.',
                ),
                backgroundColor: AppColors.error,
                duration: const Duration(seconds: 6),
              ),
            );
          }
          return;
        }

        _pollingTimer?.cancel();
        _pollingTimer = null;
        _countdownTimer?.cancel();
        _countdownTimer = null;

        // Convertir la respuesta a objetos IssuedTicket legítimos y firmados
        final List<IssuedTicket> issuedTickets = [];

        for (int i = 0; i < widget.attendees.length; i++) {
          final attInput = widget.attendees[i];
          final raw = attendeesRaw[i] as Map<String, dynamic>;
          final ticketId = raw['id'].toString().trim();
          final qrCode = (raw['productP'] ?? raw['qrCode']).toString().trim();

          issuedTickets.add(
            IssuedTicket(
              id: ticketId,
              orderId: _activeBnbResponse.orderId,
              eventTitle: widget.event.title,
              eventDate: widget.event.formattedDate,
              eventLocation: widget.event.location,
              tierName: widget.selectedTier.name,
              attendeeName: attInput.name,
              attendeeCi: attInput.ci,
              qrCode: qrCode,
              imageUrl: raw['imageUrl']?.toString(),
              voucherId: statusResp.voucherId,
              purchasedAt: DateTime.now(),
              eventStartsAt: widget.event.startsAt,
            ),
          );
        }

        // Guardar automáticamente en la billetera local del teléfono (cero login)
        await _storageService.saveTickets(issuedTickets);

        if (!mounted) return;

        // Navegar a la pantalla de confirmación y tickets
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (context) => PaymentSuccessScreen(
              event: widget.event,
              tickets: issuedTickets,
              voucherId: statusResp.voucherId,
            ),
          ),
        );
      } else if (statusResp.status == PaymentVerificationStatus.expired) {
        _pollingTimer?.cancel();
        _pollingTimer = null;
        _countdownTimer?.cancel();
        _countdownTimer = null;
        if (mounted) {
          setState(() {
            _isExpired = true;
          });
        }
        if (isManual && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('El código QR ha expirado en el banco. Generá una nueva orden.'),
              backgroundColor: AppColors.warning,
            ),
          );
        }
      } else {
        // PENDING
        if (isManual && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Aún no detectamos la transferencia en el banco. Si ya pagaste, esperá unos segundos.'),
              backgroundColor: AppColors.fg,
              duration: Duration(seconds: 3),
            ),
          );
        }
      }
    } catch (e) {
      if (isManual) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Error al consultar: ${e.toString().replaceAll("Exception: ", "")}'),
              backgroundColor: AppColors.error,
            ),
          );
        }
      } else {
        _consecutivePollFailures++;
        if (mounted) {
          setState(() {});
          if (_consecutivePollFailures % 3 == 0) {
            ScaffoldMessenger.of(context).hideCurrentSnackBar();
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  "No pudimos verificar el pago. Verificá tu conexión o tocá 'Ya realicé el pago' para reintentar manualmente.",
                ),
                backgroundColor: AppColors.error,
                duration: Duration(seconds: 4),
              ),
            );
          }
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _isChecking = false;
        });
      } else {
        _isChecking = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, color: AppColors.border),
        ),
        title: Text(
          _isExpired ? 'Orden Expirada' : 'Pago con QR Simple BNB',
          style: const TextStyle(color: AppColors.fg, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        leading: IconButton(
          icon: const Icon(Icons.close, color: AppColors.fg),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: _isExpired ? _buildExpiredView() : _buildActiveQrView(),
    );
  }

  Widget _buildExpiredView() {
    return BnbExpiredView(
      bnbResponse: _activeBnbResponse,
      onBack: () => Navigator.pop(context),
    );
  }

  Widget _buildActiveQrView() {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        // Banner explicativo seguro
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.successBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.success.withValues(alpha: 0.3)),
          ),
          child: Row(
            children: [
              const Icon(Icons.lock_outline, color: AppColors.success, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Pago seguro acreditado directamente por la Red BNB / Banco Central',
                  style: TextStyle(
                    color: AppColors.success.withValues(alpha: 0.9),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),

        // Monto a Pagar
        Center(
          child: Column(
            children: [
              const Text('Monto total a transferir', style: TextStyle(color: AppColors.fgMuted, fontSize: 13)),
              const SizedBox(height: 4),
              Text(
                'Bs. ${_activeBnbResponse.totalAmount.toStringAsFixed(2)}',
                style: const TextStyle(
                  color: AppColors.accent,
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '${_activeBnbResponse.eventTitle} • ${widget.selectedTier.name} (${widget.attendees.length} entrada${widget.attendees.length > 1 ? 's' : ''})',
                style: const TextStyle(color: AppColors.fgMuted, fontSize: 13),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        // Banner de advertencia tras fallos de conexión en el sondeo automático
        if (_consecutivePollFailures >= 3) ...[
          Container(
            key: const Key('bnb_poll_failure_banner'),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: AppColors.error.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.error.withValues(alpha: 0.4)),
            ),
            child: const Row(
              children: [
                Icon(Icons.wifi_off_rounded, color: AppColors.error, size: 20),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    "No pudimos verificar el pago. Verificá tu conexión o tocá 'Ya realicé el pago' para reintentar manualmente.",
                    style: TextStyle(
                      color: AppColors.error,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],

        // Contenedor con el Código QR Simple de BNB (modularizado)
        BnbQrContainer(
          qrBytes: _qrBytes,
          isFailed: _qrDecodeFailed,
          onRetry: _regenerateQr,
          isRetrying: _isRetryingQr,
          retryFailed: _retryFailed,
          retryErrorMessage: _retryErrorMessage,
        ),
        const SizedBox(height: 20),

        // Contador de expiración (modularizado) - se oculta si falló el QR
        if (!_qrDecodeFailed) ...[
          BnbCountdownBadge(
            secondsRemaining: _secondsRemaining,
            formattedTime: _formattedTimeRemaining,
          ),
          const SizedBox(height: 28),
        ],

        // Botón Principal: "Ya realicé el pago" (deshabilitado si falló el QR)
        ElevatedButton(
          onPressed: (_isChecking || _qrDecodeFailed) ? null : () => _verifyPayment(isManual: true),
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: AppColors.accentFg,
            disabledBackgroundColor: AppColors.accent.withValues(alpha: 0.7),
            disabledForegroundColor: AppColors.accentFg,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            padding: const EdgeInsets.symmetric(vertical: 16),
            elevation: 0,
          ),
          child: _isChecking
              ? const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                    ),
                    SizedBox(width: 12),
                    Text('Verificando...', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  ],
                )
              : const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.check_circle_outline, size: 20),
                    SizedBox(width: 8),
                    Text(
                      'Ya realicé el pago',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
        ),
        const SizedBox(height: 12),

        // Texto informativo de sondeo automático
        const Center(
          child: Text(
            'La aplicación verifica automáticamente cada 4 segundos.',
            style: TextStyle(color: AppColors.fgMuted, fontSize: 12),
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }
}

