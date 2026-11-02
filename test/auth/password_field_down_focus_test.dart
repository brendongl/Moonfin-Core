import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The caret blink never stops on its own, so settle with fixed pumps.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Fleet 1.2.1: DOWN from the sign-in password field landed on Back on one
/// box and Connection on another. Android closing its IME ends the text input
/// connection, Flutter unfocuses the hidden field, and focus fell to the
/// route scope, so DOWN started directional traversal from nowhere.
void main() {
  testWidgets('closing the system IME hands focus back so DOWN reaches Sign in',
      (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final fieldKey = GlobalKey<CustomTVTextFieldState>();
    final passwordFocus = FocusNode(debugLabel: 'password');
    final backFocus = FocusNode(debugLabel: 'back');
    final signInFocus = FocusNode(debugLabel: 'signIn');
    final connectionFocus = FocusNode(debugLabel: 'connection');
    addTearDown(passwordFocus.dispose);
    addTearDown(backFocus.dispose);
    addTearDown(signInFocus.dispose);
    addTearDown(connectionFocus.dispose);
    // The login screen's own wiring: DOWN from the password wrapper is Sign in.
    passwordFocus.onKeyEvent = (node, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.arrowDown) {
        signInFocus.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              Focus(
                focusNode: passwordFocus,
                child: CustomTVTextField(
                  key: fieldKey,
                  controller: controller,
                  keyboardStyle: KeyboardStyle.native,
                  textFieldType: TextFieldType.password,
                  popParentOnKeyboardClose: false,
                ),
              ),
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    focusNode: backFocus,
                    onPressed: () {},
                    child: const Text('Back'),
                  ),
                  TextButton(
                    focusNode: signInFocus,
                    onPressed: () {},
                    child: const Text('Sign in'),
                  ),
                  TextButton(
                    focusNode: connectionFocus,
                    onPressed: () {},
                    child: const Text('Connection: CDN 1'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    passwordFocus.requestFocus();
    await _settle(tester);
    fieldKey.currentState!.openKeyboard();
    await _settle(tester);
    expect(passwordFocus.hasPrimaryFocus, isFalse,
        reason: 'the hidden TextField holds focus while the IME is up');
    expect(passwordFocus.hasFocus, isTrue);

    await tester.enterText(find.byType(TextField), 'secret-password');
    // What Android does when the IME is dismissed with BACK.
    tester.testTextInput.closeConnection();
    await _settle(tester);

    expect(passwordFocus.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _settle(tester);
    expect(signInFocus.hasPrimaryFocus, isTrue);
    expect(backFocus.hasFocus, isFalse);
    expect(connectionFocus.hasFocus, isFalse);
  });
}
