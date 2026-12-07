import 'package:flutter/material.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:omastro/core/bloc/app_bloc_observer.dart';
import 'package:omastro/core/responsive/responsive_provider.dart';
import 'package:omastro/core/theme/app_theme.dart';
import 'package:omastro/core/services/notification_service.dart';
import 'package:omastro/core/services/permission_service.dart';
import 'package:omastro/core/services/onboarding_service.dart';
import 'app/route.dart';
import 'features/auth/bloc/auth_bloc.dart';
import 'features/auth/bloc/auth_event.dart';
import 'features/auth/bloc/auth_state.dart';
import 'features/wallet/bloc/wallet_bloc.dart';
import 'features/wallet/bloc/wallet_event.dart';
import 'features/profile/bloc/profile_bloc.dart';
import 'features/profile/bloc/profile_event.dart';
import 'features/chat/bloc/chat_bloc.dart';
import 'features/astrologers/bloc/astrologers_bloc.dart';
import 'features/astrologers/bloc/astrologers_event.dart';
import 'features/reviews/bloc/reviews_bloc.dart';
import 'features/astrologer_dashboard/bloc/astrologer_dashboard_bloc.dart';
import 'package:zego_uikit_prebuilt_call/zego_uikit_prebuilt_call.dart';
import 'features/call/widgets/incoming_call_listener.dart';

import 'package:omastro/core/utils/firestore_sync_helper.dart';
import 'package:omastro/core/services/background_notification_service.dart';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'firebase_options.dart';

Future<void> main() async {
  WidgetsBinding widgetsBinding = WidgetsFlutterBinding.ensureInitialized();
  // 1. Lock the screen on cold boot
  FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);

  // Initialize dotenv and Supabase
  try {
    await dotenv.load(fileName: ".env");
    await Supabase.initialize(
      url: dotenv.env['SUPABASE_URL'] ?? '',
      publishableKey: dotenv.env['SUPABASE_PUBLISHABLE_KEY'] ?? '',
    );
  } catch (e) {
    debugPrint('[main] Supabase / dotenv init error: $e');
  }

  // Initialize Firebase
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (e) {
    debugPrint('[main] Firebase init error: $e');
  }
  globalAuthBloc.add(CheckAuthStatus());

  // Sync astrologers from Supabase to Firestore asynchronously
  try {
    FirestoreSyncHelper.syncAstrologersToFirestore();
  } catch (e) {
    debugPrint('[main] FirestoreSyncHelper error: $e');
  }

  // Initialize Onboarding status cache
  try {
    await OnboardingService.init();
  } catch (e) {
    debugPrint('[main] OnboardingService init error: $e');
  }

  // Register FCM background message handler (works when app is background/terminated)
  try {
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  } catch (e) {
    debugPrint('[main] FirebaseMessaging background handler error: $e');
  }

  // Initialize Google Sign-In with Web Client ID for Supabase validation
  try {
    await AuthBloc.ensureGoogleSignInInitialized();
  } catch (e) {
    debugPrint('[main] GoogleSignIn init error: $e');
  }

  // Initialize the global BlocObserver for tracking state changes
  Bloc.observer = AppBlocObserver();

  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  @override
  void initState() {
    super.initState();
    // Release native splash once Flutter renders, then request permissions and start services safely.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FlutterNativeSplash.remove();
      _initRuntimeServices();
    });
  }

  Future<void> _initRuntimeServices() async {
    try {
      await PermissionService.requestAppPermissions();
    } catch (e) {
      debugPrint('[main] PermissionService error: $e');
    }

    try {
      await NotificationService().init();
    } catch (e) {
      debugPrint('[main] NotificationService init error: $e');
    }

    try {
      await initBackgroundNotificationService();
    } catch (e) {
      debugPrint('[main] initBackgroundNotificationService error: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      providers: [
        BlocProvider.value(value: globalAuthBloc),
        BlocProvider(create: (_) => WalletBloc()..add(LoadWallet())),
        BlocProvider(create: (_) => ProfileBloc()),
        BlocProvider(create: (_) => ChatBloc(), lazy: false),
        BlocProvider(create: (_) => AstrologersBloc()..add(LoadAstrologers())),
        BlocProvider(create: (_) => ReviewsBloc()),
        BlocProvider(create: (_) => AstrologerDashboardBloc()),
      ],
      child: BlocListener<AuthBloc, AuthState>(
        listenWhen: (previous, current) {
          final wasLoggedIn = previous is Authenticated ||
              previous is AuthenticatedAsAstrologer ||
              previous is AstrologerOnboardingRequired;
          final isLoggedIn = current is Authenticated ||
              current is AuthenticatedAsAstrologer ||
              current is AstrologerOnboardingRequired;
          return wasLoggedIn != isLoggedIn;
        },
        listener: (context, state) {
          context.read<ProfileBloc>().add(LoadProfileEvent());
          context.read<WalletBloc>().add(LoadWallet());
        },
        child: MaterialApp.router(
          theme: AppTheme.lightTheme,
          debugShowCheckedModeBanner: false,
          routerConfig: appRouter,
          builder: (context, child) {
            return Container(
              color: const Color(0xFFFFFBF2), // Force app base background color to prevent flash
              child: Stack(
                children: [
                  IncomingCallListener(
                    child: ResponsiveBuilder(child: child ?? const SizedBox.shrink()),
                  ),
                  ZegoUIKitPrebuiltCallMiniOverlayPage(
                    contextQuery: () => rootNavigatorKey.currentState?.context ?? context,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
