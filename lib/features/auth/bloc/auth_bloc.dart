import 'dart:convert';
import 'dart:async';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:firebase_auth/firebase_auth.dart' as firebase;
import 'package:google_sign_in/google_sign_in.dart' as google_sign_in;
import 'package:supabase_flutter/supabase_flutter.dart' as supabase;
import 'auth_event.dart';
import 'auth_state.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:zego_uikit_prebuilt_call/zego_uikit_prebuilt_call.dart';
import 'package:zego_uikit_signaling_plugin/zego_uikit_signaling_plugin.dart';
import 'package:omastro/app/route.dart';

class AuthBloc extends Bloc<AuthEvent, AuthState> {
  static bool _googleSignInInitialized = false;
  static Future<void>? _googleSignInInitFuture;

  /// Ensures [google_sign_in.GoogleSignIn] is initialized exactly once.
  static Future<void> ensureGoogleSignInInitialized() async {
    if (_googleSignInInitialized) return;
    _googleSignInInitFuture ??= () async {
      try {
        if (!dotenv.isInitialized) {
          await dotenv.load(fileName: '.env');
        }
        final webClientId = dotenv.env['GOOGLE_WEB_CLIENT_ID'];
        await google_sign_in.GoogleSignIn.instance.initialize(
          clientId: kIsWeb ? webClientId : null,
          serverClientId: webClientId,
        );
        _googleSignInInitialized = true;
      } catch (e) {
        _googleSignInInitFuture = null;
        rethrow;
      }
    }();
    return _googleSignInInitFuture!;
  }

  AuthBloc() : super(AuthLoading()) {
    on<CheckAuthStatus>(_onCheckAuthStatus);

    on<SignInRequested>((event, emit) {
      emit(Authenticated());
    });

    on<GoogleSignInRequested>(_onGoogleSignInRequested);
    on<SendPhoneOtpRequested>(_onSendPhoneOtpRequested);
    on<VerifyPhoneOtpRequested>(_onVerifyPhoneOtpRequested);
    on<AstrologerSignInRequested>(_onAstrologerSignIn);
    on<AstrologerSignUpRequested>(_onAstrologerSignUp);

    on<SignOutRequested>((event, emit) async {
      emit(AuthLoading());
      try {
        await google_sign_in.GoogleSignIn.instance.signOut();
        await firebase.FirebaseAuth.instance.signOut();
        await supabase.Supabase.instance.client.auth.signOut();

        ZegoUIKitPrebuiltCallInvitationService().uninit();
      } catch (_) {}
      emit(Unauthenticated());
    });
  }

  Future<void> _onCheckAuthStatus(
    CheckAuthStatus event,
    Emitter<AuthState> emit,
  ) async {
    firebase.User? currentUser;
    try {
      currentUser = firebase.FirebaseAuth.instance.currentUser;
      if (currentUser == null) {
        emit(Unauthenticated());
        return;
      }

      final client = supabase.Supabase.instance.client;
      var res = await client
          .from('astrologers')
          .select(
            'id, name, chat_rate, call_rate, video_rate, bio, firebase_uid',
          )
          .eq('firebase_uid', currentUser.uid)
          .maybeSingle();

      if (res == null &&
          currentUser.email != null &&
          currentUser.email!.isNotEmpty) {
        try {
          final profile = await client
              .from('profiles')
              .select('id')
              .ilike('email', currentUser.email!)
              .maybeSingle();

          if (profile != null) {
            res = await client
                .from('astrologers')
                .select(
                  'id, name, chat_rate, call_rate, video_rate, bio, firebase_uid',
                )
                .eq('id', profile['id'])
                .maybeSingle();

            if (res != null) {
              try {
                await client
                    .from('astrologers')
                    .update({'firebase_uid': currentUser.uid})
                    .eq('id', res['id']);
              } catch (_) {}
            }
          }
        } catch (_) {}
      }

      if (res != null) {
        final chatRate = (res['chat_rate'] as num?)?.toDouble() ?? 0;
        final callRate = (res['call_rate'] as num?)?.toDouble() ?? 0;
        final videoRate = (res['video_rate'] as num?)?.toDouble() ?? 0;
        final bio = res['bio']?.toString() ?? '';

        _initZego(currentUser);

        if (bio.isEmpty && chatRate <= 0 && callRate <= 0 && videoRate <= 0) {
          emit(
            AstrologerOnboardingRequired(
              astrologerId: res['id'].toString(),
              firebaseUid: currentUser.uid,
              name: res['name']?.toString() ?? '',
            ),
          );
        } else {
          emit(
            AuthenticatedAsAstrologer(
              astrologerId: res['id'].toString(),
              firebaseUid: currentUser.uid,
              name: res['name']?.toString() ?? '',
            ),
          );
        }
      } else {
        await _ensureSupabaseSessionForPhoneUser(currentUser);
        if (client.auth.currentUser == null &&
            client.auth.currentSession != null) {
          try {
            await client.auth.refreshSession();
          } catch (_) {}
        }
        if (client.auth.currentUser == null &&
            (currentUser.phoneNumber == null ||
                currentUser.phoneNumber!.isEmpty)) {
          try {
            await firebase.FirebaseAuth.instance.signOut();
            await google_sign_in.GoogleSignIn.instance.signOut();
          } catch (_) {}
          emit(Unauthenticated());
          return;
        }
        _initZego(currentUser);
        emit(Authenticated());
      }
    } catch (e) {
      debugPrint('[AuthBloc] CheckAuthStatus error: $e');
      final user = currentUser;
      if (user == null) {
        emit(
          AuthError('Unable to check sign-in status: ${_formatAuthError(e)}'),
        );
        return;
      }

      await _ensureSupabaseSessionForPhoneUser(user);
      if (supabase.Supabase.instance.client.auth.currentUser == null &&
          (user.phoneNumber == null || user.phoneNumber!.isEmpty)) {
        emit(Unauthenticated());
        return;
      }
      _initZego(user);
      emit(Authenticated());
    }
  }

  void _initZego(firebase.User user) {
    try {
      final appIdRaw = dotenv.env['ZEGO_APP_ID'];
      final appSign = dotenv.env['ZEGO_APP_SIGN'];
      final appId = appIdRaw != null ? int.tryParse(appIdRaw) : null;
      if (appId == null || appSign == null || appSign.isEmpty) {
        debugPrint(
          '[AuthBloc] Skipping Zego init: missing ZEGO_APP_ID/ZEGO_APP_SIGN',
        );
        return;
      }
      final displayName = user.displayName?.trim();
      final userName = (displayName != null && displayName.isNotEmpty)
          ? displayName
          : (user.phoneNumber?.isNotEmpty == true ? user.phoneNumber! : 'User');

      ZegoUIKitPrebuiltCallInvitationService().setNavigatorKey(
        rootNavigatorKey,
      );
      ZegoUIKitPrebuiltCallInvitationService().init(
        appID: appId,
        appSign: appSign,
        userID: user.uid,
        userName: userName,
        plugins: [ZegoUIKitSignalingPlugin()],
        requireConfig: (ZegoCallInvitationData data) {
          final config = (data.type == ZegoCallType.videoCall)
              ? ZegoUIKitPrebuiltCallConfig.oneOnOneVideoCall()
              : ZegoUIKitPrebuiltCallConfig.oneOnOneVoiceCall();

          return config;
        },
      );
    } catch (e) {
      debugPrint('[AuthBloc] Zego init warning: $e');
    }
  }

  Future<void> _onGoogleSignInRequested(
    GoogleSignInRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());
    try {
      await ensureGoogleSignInInitialized();

      final google_sign_in.GoogleSignInAccount googleUser = await google_sign_in
          .GoogleSignIn
          .instance
          .authenticate();

      // 2. Obtain auth details from the request
      final google_sign_in.GoogleSignInAuthentication googleAuth =
          googleUser.authentication;
      final idToken = googleAuth.idToken;

      String? accessToken;
      try {
        final authClient = googleUser.authorizationClient;
        final authData = await authClient.authorizationForScopes([
          'email',
          'profile',
        ]);
        accessToken = authData?.accessToken;
      } catch (scopeErr) {
        debugPrint('[AuthBloc] Google scope authorization warning: $scopeErr');
      }

      if (idToken == null) {
        emit(const AuthError('Missing Google ID Token'));
        return;
      }

      // 3. Authenticate with Firebase
      final credential = firebase.GoogleAuthProvider.credential(
        accessToken: accessToken,
        idToken: idToken,
      );
      final userCred = await firebase.FirebaseAuth.instance
          .signInWithCredential(credential);
      final firebaseUser = userCred.user;
      if (firebaseUser == null) {
        emit(const AuthError('Firebase sign-in returned no user.'));
        return;
      }

      // 4. Authenticate with Supabase
      try {
        await supabase.Supabase.instance.client.auth.signInWithIdToken(
          provider: supabase.OAuthProvider.google,
          idToken: idToken,
          accessToken: accessToken,
        );
      } catch (supaErr) {
        // Keep Firebase and Supabase sessions consistent so user isn't half-signed-in
        try {
          await firebase.FirebaseAuth.instance.signOut();
          await google_sign_in.GoogleSignIn.instance.signOut();
        } catch (_) {}
        rethrow;
      }

      // 5. Sync Google User Details to public.profiles table
      final supabaseUser = supabase.Supabase.instance.client.auth.currentUser;
      if (supabaseUser != null) {
        try {
          final profile = await supabase.Supabase.instance.client
              .from('profiles')
              .select()
              .eq('id', supabaseUser.id)
              .maybeSingle();

          if (profile == null) {
            // Create profile with details fetched from Google Sign-In
            await supabase.Supabase.instance.client.from('profiles').upsert({
              'id': supabaseUser.id,
              'full_name': googleUser.displayName ?? '',
              'email': googleUser.email,
              'avatar_url': googleUser.photoUrl ?? '',
              'created_at': DateTime.now().toIso8601String(),
              'updated_at': DateTime.now().toIso8601String(),
            }, onConflict: 'id');
          } else {
            // Update profile with details from Google only if they are missing/empty in DB
            final Map<String, dynamic> updates = {};
            if ((profile['full_name'] == null ||
                    profile['full_name'].toString().isEmpty) &&
                googleUser.displayName != null) {
              updates['full_name'] = googleUser.displayName;
            }
            if (profile['email'] == null ||
                profile['email'].toString().isEmpty) {
              updates['email'] = googleUser.email;
            }
            if ((profile['avatar_url'] == null ||
                    profile['avatar_url'].toString().isEmpty) &&
                googleUser.photoUrl != null) {
              updates['avatar_url'] = googleUser.photoUrl;
            }

            if (updates.isNotEmpty) {
              updates['updated_at'] = DateTime.now().toIso8601String();
              await supabase.Supabase.instance.client
                  .from('profiles')
                  .update(updates)
                  .eq('id', supabaseUser.id);
            }
          }
        } catch (dbError) {
          debugPrint('Error syncing Google profile to Supabase: $dbError');
        }
      }

      _initZego(firebaseUser);
      emit(Authenticated());
    } on google_sign_in.GoogleSignInException catch (e) {
      if (e.code == google_sign_in.GoogleSignInExceptionCode.canceled ||
          e.code == google_sign_in.GoogleSignInExceptionCode.interrupted) {
        emit(Unauthenticated());
      } else {
        emit(AuthError(_formatAuthError(e)));
      }
    } catch (e) {
      emit(AuthError(_formatAuthError(e)));
    }
  }

  String _generateDeterministicPassword(
    String phoneNumber, {
    String? saltOverride,
  }) {
    final salt =
        saltOverride ??
        dotenv.env['PHONE_AUTH_SECRET_SALT'] ??
        'default_omastro_salt_9191';
    final bytes = utf8.encode(phoneNumber + salt);
    final digest = sha256.convert(bytes);
    return digest.toString();
  }

  Future<void> _onSendPhoneOtpRequested(
    SendPhoneOtpRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());
    final completer = Completer<AuthState>();
    var codeSent = false;

    try {
      await firebase.FirebaseAuth.instance.verifyPhoneNumber(
        phoneNumber: event.phoneNumber,
        verificationCompleted: (firebase.PhoneAuthCredential credential) async {
          if (codeSent) return;
          try {
            await _completePhoneSignIn(credential);
            if (!completer.isCompleted) {
              completer.complete(Authenticated());
            }
          } catch (e) {
            if (!completer.isCompleted) {
              completer.complete(
                AuthError('Verification failed: ${_formatAuthError(e)}'),
              );
            }
          }
        },
        verificationFailed: (firebase.FirebaseAuthException e) {
          if (!completer.isCompleted) {
            completer.complete(
              AuthError(e.message ?? 'Phone verification failed'),
            );
          }
        },
        codeSent: (String verificationId, int? resendToken) {
          codeSent = true;
          if (!completer.isCompleted) {
            completer.complete(PhoneOtpSentState(verificationId));
          }
        },
        codeAutoRetrievalTimeout: (String verificationId) {
          if (!completer.isCompleted) {
            completer.complete(PhoneOtpSentState(verificationId));
          }
        },
      );

      final state = await completer.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => const AuthError(
          'OTP request timed out. Please check your connection and try again.',
        ),
      );
      emit(state);
    } catch (e) {
      emit(AuthError('Failed to send OTP: ${_formatAuthError(e)}'));
    }
  }

  Future<void> _onVerifyPhoneOtpRequested(
    VerifyPhoneOtpRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());
    try {
      final credential = firebase.PhoneAuthProvider.credential(
        verificationId: event.verificationId,
        smsCode: event.otp,
      );
      await _completePhoneSignIn(credential);
      emit(Authenticated());
    } catch (e) {
      emit(AuthError('Verification failed: ${_formatAuthError(e)}'));
    }
  }

  Future<void> _ensureSupabaseSessionForPhoneUser(firebase.User user) async {
    final phoneNum = user.phoneNumber;
    if (phoneNum == null || phoneNum.isEmpty) return;
    if (supabase.Supabase.instance.client.auth.currentUser != null) return;
    try {
      await _signInOrUpSupabasePhone(user);
    } catch (e) {
      debugPrint('[AuthBloc] Warning restoring Supabase phone session: $e');
    }
  }

  Future<void> _signInOrUpSupabasePhone(firebase.User user) async {
    final phoneKey = user.phoneNumber ?? 'unknown';
    final dummyEmail = 'phone_${phoneKey.replaceAll('+', '')}@gmail.com';
    final password = _generateDeterministicPassword(phoneKey);

    try {
      await supabase.Supabase.instance.client.auth.signInWithPassword(
        email: dummyEmail,
        password: password,
      );
    } on supabase.AuthException catch (e) {
      final msgLower = e.message.toLowerCase();
      final isInvalidCreds =
          msgLower.contains('invalid login credentials') ||
          e.code == 'invalid_credentials' ||
          e.statusCode == '400';
      if (isInvalidCreds) {
        try {
          await supabase.Supabase.instance.client.auth.signUp(
            email: dummyEmail,
            password: password,
          );
        } on supabase.AuthException catch (signUpErr) {
          final signUpMsg = signUpErr.message.toLowerCase();
          if (signUpMsg.contains('already registered') ||
              signUpErr.code == 'user_already_exists') {
            final legacyPassword = _generateDeterministicPassword(
              phoneKey,
              saltOverride: 'default_omastro_salt_9191',
            );
            await supabase.Supabase.instance.client.auth.signInWithPassword(
              email: dummyEmail,
              password: legacyPassword,
            );
          } else {
            rethrow;
          }
        }
      } else {
        rethrow;
      }
    }
  }

  Future<void> _completePhoneSignIn(
    firebase.PhoneAuthCredential credential,
  ) async {
    final userCredential = await firebase.FirebaseAuth.instance
        .signInWithCredential(credential);
    final user = userCredential.user;
    if (user == null) throw Exception('Firebase user is null');

    final dummyEmail =
        'phone_${user.phoneNumber?.replaceAll('+', '') ?? 'unknown'}@gmail.com';
    await _signInOrUpSupabasePhone(user);

    final supabaseUser = supabase.Supabase.instance.client.auth.currentUser;
    if (supabaseUser != null) {
      try {
        final profile = await supabase.Supabase.instance.client
            .from('profiles')
            .select()
            .eq('id', supabaseUser.id)
            .maybeSingle();

        final phoneNum = user.phoneNumber ?? '';
        if (profile == null) {
          final displayName =
              user.displayName ??
              (phoneNum.isNotEmpty ? 'User $phoneNum' : 'User');
          await supabase.Supabase.instance.client.from('profiles').upsert({
            'id': supabaseUser.id,
            'full_name': displayName,
            'email': dummyEmail,
            'avatar_url': user.photoURL ?? '',
            'phone': phoneNum,
            'created_at': DateTime.now().toIso8601String(),
            'updated_at': DateTime.now().toIso8601String(),
          }, onConflict: 'id');
        } else if ((profile['phone'] == null ||
                profile['phone'].toString().isEmpty) &&
            phoneNum.isNotEmpty) {
          await supabase.Supabase.instance.client
              .from('profiles')
              .update({
                'phone': phoneNum,
                'updated_at': DateTime.now().toIso8601String(),
              })
              .eq('id', supabaseUser.id);
        }
      } catch (e) {
        debugPrint('[AuthBloc] Error auto-creating phone OTP profile: $e');
      }
    }

    _initZego(user);
  }

  // Ensures the single Supabase client is authenticated as the same email
  // that has just been verified by Firebase. Never reuse another user's session.
  Future<supabase.User> _ensureAstrologerSupabaseSession({
    required String email,
    required String password,
  }) async {
    final client = supabase.Supabase.instance.client;
    final normalizedEmail = email.trim().toLowerCase();
    final activeUser = client.auth.currentUser;

    if (activeUser != null &&
        (activeUser.email ?? '').trim().toLowerCase() == normalizedEmail) {
      return activeUser;
    }

    // A Supabase client has one active session. Clear a session belonging to
    // another app account before authenticating this astrologer.
    if (activeUser != null) {
      await client.auth.signOut();
    }

    try {
      final response = await client.auth.signInWithPassword(
        email: normalizedEmail,
        password: password,
      );
      final user = response.user ?? client.auth.currentUser;
      if (user == null) {
        throw Exception('Supabase sign-in completed without a user session.');
      }
      return user;
    } on supabase.AuthException catch (signInError) {
      final message = signInError.message.toLowerCase();
      final invalidCredentials =
          signInError.code == 'invalid_credentials' ||
          message.contains('invalid login credentials') ||
          message.contains('user not found');
      if (!invalidCredentials) rethrow;
    }

    // Firebase has already verified this email/password pair. Provision the
    // matching Supabase identity if it does not exist yet.
    try {
      final response = await client.auth.signUp(
        email: normalizedEmail,
        password: password,
      );
      final user = response.user;
      final session = response.session;
      if (user == null || session == null) {
        throw Exception(
          'Supabase requires email confirmation before this account can finish setup. '
          'Confirm the email, then sign in again.',
        );
      }
      return user;
    } on supabase.AuthException catch (signUpError) {
      final message = signUpError.message.toLowerCase();
      if (signUpError.code == 'user_already_exists' ||
          message.contains('already registered') ||
          message.contains('already exists')) {
        throw Exception(
          'This email already has a Supabase account with a different password. '
          'Use the matching password or reset that account password.',
        );
      }
      rethrow;
    }
  }

  // â”€â”€ Astrologer Authentication â”€â”€

  Future<void> _onAstrologerSignIn(
    AstrologerSignInRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());
    try {
      final email = event.email.trim();
      final password = event.password;

      // 1. Sign in with Firebase (email/password), with migration fallback if account exists in Supabase
      firebase.User? firebaseUser;
      try {
        final firebaseCred = await firebase.FirebaseAuth.instance
            .signInWithEmailAndPassword(email: email, password: password);
        firebaseUser = firebaseCred.user;
      } on firebase.FirebaseAuthException catch (fbErr) {
        final canMigrateFromSupabase =
            fbErr.code == 'user-not-found' ||
            fbErr.code == 'invalid-credential' ||
            fbErr.code == 'INVALID_LOGIN_CREDENTIALS';
        if (!canMigrateFromSupabase) rethrow;

        // Verify credentials against Supabase before provisioning Firebase user in new project
        final supaClient = supabase.Supabase.instance.client;
        try {
          await supaClient.auth.signInWithPassword(
            email: email,
            password: password,
          );
        } catch (_) {
          rethrow;
        }

        // Only auto-provision Firebase account if email already belongs to a profile/astrologer in Supabase
        final existingAstro = await supaClient
            .from('profiles')
            .select('id, full_name')
            .ilike('email', email)
            .maybeSingle();
        if (existingAstro == null) rethrow;

        final createdCred = await firebase.FirebaseAuth.instance
            .createUserWithEmailAndPassword(email: email, password: password);
        firebaseUser = createdCred.user;
        final fullName = existingAstro['full_name']?.toString() ?? '';
        if (firebaseUser != null && fullName.isNotEmpty) {
          await firebaseUser.updateDisplayName(fullName);
        }
      }

      if (firebaseUser == null) {
        throw Exception('Firebase sign-in returned null user');
      }

      debugPrint(
        '[AuthBloc] Astrologer Firebase sign-in success: ${firebaseUser.uid}',
      );

      // 2. Establish a matching Supabase session. Do not continue with a
      // stale session belonging to a different User/Astrologer account.
      await _ensureAstrologerSupabaseSession(email: email, password: password);

      // 3. Look up astrologer profile in Supabase
      final astrologerRow = await _findOrCreateAstrologerRow(
        firebaseUid: firebaseUser.uid,
        name: firebaseUser.displayName ?? email.split('@').first,
        email: email,
      );

      _initZego(firebaseUser);

      // 4. Check if onboarding is complete (rates are set and not all default zeros)
      final chatRate = (astrologerRow['chat_rate'] as num?)?.toDouble() ?? 0;
      final callRate = (astrologerRow['call_rate'] as num?)?.toDouble() ?? 0;
      final videoRate = (astrologerRow['video_rate'] as num?)?.toDouble() ?? 0;
      final bio = astrologerRow['bio']?.toString() ?? '';

      if (bio.isEmpty && chatRate <= 0 && callRate <= 0 && videoRate <= 0) {
        emit(
          AstrologerOnboardingRequired(
            astrologerId: astrologerRow['id'].toString(),
            firebaseUid: firebaseUser.uid,
            name: astrologerRow['name']?.toString() ?? '',
          ),
        );
      } else {
        emit(
          AuthenticatedAsAstrologer(
            astrologerId: astrologerRow['id'].toString(),
            firebaseUid: firebaseUser.uid,
            name: astrologerRow['name']?.toString() ?? '',
          ),
        );
      }
    } catch (e) {
      debugPrint('[AuthBloc] Astrologer sign-in error: $e');
      emit(AuthError('Astrologer sign-in failed: ${_formatAuthError(e)}'));
    }
  }

  Future<void> _onAstrologerSignUp(
    AstrologerSignUpRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());

    var authStage = 'Starting registration';

    try {
      final email = event.email.trim();
      final password = event.password;
      final name = event.name.trim();

      if (email.isEmpty || password.isEmpty || name.isEmpty) {
        throw Exception('Name, email and password are required.');
      }

      // Create the Firebase identity, or sign in if this is a retry after a
      // previous partial registration. Never delete a valid Firebase account
      // just because the Supabase/database step failed.
      firebase.User? firebaseUser;

      authStage = 'Firebase account creation';

      try {
        final credential = await firebase.FirebaseAuth.instance
            .createUserWithEmailAndPassword(email: email, password: password);
        firebaseUser = credential.user;
      } on firebase.FirebaseAuthException catch (error) {
        if (error.code != 'email-already-in-use') rethrow;

        authStage = 'Firebase existing account sign-in';

        final credential = await firebase.FirebaseAuth.instance
            .signInWithEmailAndPassword(email: email, password: password);
        firebaseUser = credential.user;
      }

      if (firebaseUser == null) {
        throw Exception('Firebase returned no user.');
      }

      if ((firebaseUser.displayName ?? '').trim().isEmpty) {
        await firebaseUser.updateDisplayName(name);
        await firebaseUser.reload();
        firebaseUser =
            firebase.FirebaseAuth.instance.currentUser ?? firebaseUser;
      }

      debugPrint(
        '[AuthBloc] Astrologer Firebase identity ready: ${firebaseUser.uid}',
      );

      // The Supabase UUID is the PK/FK for profiles and astrologers. The
      // Firebase UID belongs only in astrologers.firebase_uid.
      authStage = 'Supabase authentication';

      final supabaseUser = await _ensureAstrologerSupabaseSession(
        email: email,
        password: password,
      );

      final now = DateTime.now().toIso8601String();

      authStage = 'Supabase profile creation';

      await supabase.Supabase.instance.client.from('profiles').upsert({
        'id': supabaseUser.id,
        'full_name': name,
        'email': email,
        'created_at': now,
        'updated_at': now,
      }, onConflict: 'id');

      authStage = 'Astrologer database creation';

      final inserted = await supabase.Supabase.instance.client
          .from('astrologers')
          .upsert({
            'id': supabaseUser.id,
            'name': name,
            'firebase_uid': firebaseUser.uid,
            'bio': '',
            'experience_years': 0,
            'languages': <String>[],
            'skills': <String>[],
            'categories': <String>[],
            'price_per_minute': 0,
            'chat_rate': 0,
            'call_rate': 0,
            'video_rate': 0,
            'updated_at': now,
          }, onConflict: 'id')
          .select()
          .single();

      _initZego(firebaseUser);

      emit(
        AstrologerOnboardingRequired(
          astrologerId: inserted['id'].toString(),
          firebaseUid: firebaseUser.uid,
          name: name,
        ),
      );
    } catch (e) {
      debugPrint('[AuthBloc] Registration failed at: $authStage');
      debugPrint('[AuthBloc] Actual error: $e');

      emit(
        AuthError(
          'Astrologer sign-up failed at $authStage: ${_formatAuthError(e)}',
        ),
      );
    }
  }

  /// Find astrologer row by firebase_uid or email, or create one if missing
  Future<Map<String, dynamic>> _findOrCreateAstrologerRow({
    required String firebaseUid,
    required String name,
    String? email,
  }) async {
    final client = supabase.Supabase.instance.client;

    // 1. Try to find existing row by firebase_uid
    var existing = await client
        .from('astrologers')
        .select()
        .eq('firebase_uid', firebaseUid)
        .maybeSingle();

    if (existing != null) return existing;

    // 2. Try to find existing row by email (lookup profiles table first, since astrologers has no email column)
    String? existingProfileId;
    if (email != null && email.isNotEmpty) {
      try {
        final profile = await client
            .from('profiles')
            .select('id')
            .ilike('email', email)
            .maybeSingle();

        if (profile != null) {
          existingProfileId = profile['id']?.toString();
          existing = await client
              .from('astrologers')
              .select()
              .eq('id', profile['id'])
              .maybeSingle();

          if (existing != null) {
            try {
              await client
                  .from('astrologers')
                  .update({'firebase_uid': firebaseUid})
                  .eq('id', existing['id']);
              existing['firebase_uid'] = firebaseUid;
            } catch (_) {}
            return existing;
          }
        }
      } catch (err) {
        debugPrint('[AuthBloc] Warning looking up astrologer by email: $err');
      }
    }

    // 3. Not found - create a new row using a valid UUID (never a Firebase UID)
    debugPrint(
      '[AuthBloc] No astrologer row found for firebase_uid=$firebaseUid, creating...',
    );
    final currentSupaUser = client.auth.currentUser;
    final rowId = currentSupaUser?.id ?? existingProfileId;
    if (rowId == null || rowId.isEmpty) {
      throw Exception('Unable to resolve Supabase profile ID for astrologer.');
    }

    // Ensure profiles entry exists to satisfy foreign key fk_astrologers_profile_id
    await client.from('profiles').upsert({
      'id': rowId,
      'full_name': name,
      if (email != null && email.isNotEmpty) 'email': email,
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    }, onConflict: 'id');

    final inserted = await client
        .from('astrologers')
        .upsert({
          'id': rowId,
          'name': name,
          'firebase_uid': firebaseUid,
          'bio': '',
          'experience_years': 0,
          'languages': <String>[],
          'skills': <String>[],
          'categories': <String>[],
          'price_per_minute': 0,
          'chat_rate': 0,
          'call_rate': 0,
          'video_rate': 0,
        }, onConflict: 'id')
        .select()
        .single();

    return inserted;
  }

  String _formatAuthError(Object error) {
    final errorStr = error.toString();
    if (errorStr.contains('invalid-email') ||
        errorStr.contains('badly formatted')) {
      return 'Invalid email address. Please make sure there are no spaces or invalid characters.';
    } else if (errorStr.contains('email-already-in-use') ||
        errorStr.contains('23505')) {
      return 'An account with this email already exists. Please sign in instead.';
    } else if (errorStr.contains('weak-password')) {
      return 'Password is too weak. Please use at least 6 characters.';
    } else if (errorStr.contains('wrong-password') ||
        errorStr.contains('invalid-credential') ||
        errorStr.contains('Invalid login credentials')) {
      return 'Incorrect email or password. Please try again.';
    } else if (errorStr.contains('user-not-found')) {
      return 'No account found with this email. Please sign up.';
    } else if (errorStr.contains('network-request-failed') ||
        errorStr.contains('SocketException') ||
        errorStr.contains('Network') ||
        errorStr.contains('Connection timed out') ||
        errorStr.contains('host-lookup')) {
      return 'Network connection error. Please check your internet connection.';
    } else if (errorStr.contains('ApiException: 16') ||
        errorStr.contains('status code: 16') ||
        errorStr.contains('reauth failed') ||
        errorStr.contains('DEVELOPER_ERROR')) {
      return 'Account verification failed. Please check your network or account settings.';
    } else if (error is google_sign_in.GoogleSignInException) {
      if (error.code ==
              google_sign_in
                  .GoogleSignInExceptionCode
                  .clientConfigurationError ||
          error.code ==
              google_sign_in
                  .GoogleSignInExceptionCode
                  .providerConfigurationError) {
        return 'Google Sign-In configuration error. Please check app settings.';
      }
      if (error.code ==
          google_sign_in.GoogleSignInExceptionCode.uiUnavailable) {
        return 'Google Sign-In UI is currently unavailable. Please try again.';
      }
      return error.description ?? 'Google Sign-In failed. Please try again.';
    } else if (errorStr.contains('canceled') ||
        errorStr.contains('cancelled')) {
      return 'Sign-in was cancelled.';
    } else if (errorStr.contains('Unacceptable audience')) {
      return 'Google Sign-In client ID mismatch with backend. Please contact support.';
    } else if (errorStr.contains('PostgrestException') ||
        errorStr.contains('foreign key constraint')) {
      return 'Database synchronization error. Please contact support or try again later.';
    }

    if (error is firebase.FirebaseAuthException) {
      return error.message ?? errorStr;
    }
    return errorStr
        .replaceFirst('Exception: ', '')
        .replaceFirst('Exception', '');
  }
}

final globalAuthBloc = AuthBloc();
