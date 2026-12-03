# supabase_in_app_messaging example

One screen with three buttons. Each one shows the same campaign as a banner, a modal or a card. Tap a button on the message, swipe it away, press back or tap outside it.

The campaign is inline in `lib/main.dart`, so the example needs no Supabase project.

## Run it

The platform runners are not checked in. From this `example/` directory, generate the ones you need once (`--empty` keeps `lib/main.dart` and adds no test), then run:

```sh
flutter create --empty --platforms=android,ios,web .
flutter run
```
