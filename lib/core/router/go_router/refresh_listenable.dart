import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/router/deep_linking/my_app_links.dart';

// For temporary storage of the link received from AppLinks.
String newUrlFromAppLink = '';

class RefreshListenable extends ChangeNotifier {
  RefreshListenable(this.ref) {
    ref.listen(myAppLinksProvider, (_, next) {
      if (next.value != null) {
        newUrlFromAppLink = next.value!;
        notifyListeners();
      }
    });
    ref.listen(Preferences.privacyDisclosure, (_, _) => notifyListeners());
    ref.listen(Preferences.introCompleted, (_, _) => notifyListeners());
  }
  final Ref ref;
}
