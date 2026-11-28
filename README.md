# OUTSIDE

Native iOS app for a private directory of lawful local services and independent professionals in Moscow and the Moscow region.

## Stack

- SwiftUI, iOS 17+
- Supabase Auth (email/password) and PostgREST
- Supabase PostgreSQL with Row Level Security
- Codemagic unsigned IPA workflow for Sideloadly

This project is not a sexual-services marketplace. Listings are limited to lawful professional services and must comply with applicable law and platform rules.

## Configure Supabase

1. Create a Supabase project.
2. Open **SQL Editor** and run `supabase/schema.sql`.
3. In the SQL Editor, create invitation codes, for example:
   ```sql
   insert into public.invitations(code, max_uses)
   values ('OUTSIDE-CHANGE-ME', 1);
   ```
4. In Authentication settings, configure email confirmation and allowed redirect URLs.
5. Copy the project URL and the public anon/publishable key. Never put a service-role key in the iOS app.

## Configure Codemagic

Add these environment variables to the Codemagic application (or an environment group):

- `OUTSIDE_SUPABASE_URL`: Supabase project URL, e.g. `https://your-project.supabase.co`
- `OUTSIDE_SUPABASE_ANON_KEY`: public anon/publishable key

Connect this repository and run the `outside-iphone-ipa` workflow. It generates the Xcode project, builds an unsigned IPA and publishes it as an artifact. Install that IPA using Sideloadly.

## Current MVP

- Email/password registration and login
- Invitation-only registration enforced by a database trigger
- Dark SwiftUI interface
- Public active listing feed for authenticated users
- Search by title, description, city, district and metro text
- Category filters
- Create, hide, restore and delete own listings
- Supabase-backed shared data and session storage in iOS Keychain

## Important implementation notes

- The invitation trigger consumes a code when the Supabase Auth user is created. If email confirmation is enabled, an unconfirmed user still consumes the invitation.
- Supabase free projects may pause after inactivity. Free tier limits and availability can change; check the current Supabase dashboard.
- The initial MVP uses text-based location fields. A curated Moscow/Moscow Region district and metro dataset, image storage, favorites, admin tools, payments and richer filters are subsequent milestones.
- Before public launch, add moderation workflows, content reporting, account deletion, privacy disclosures, data retention rules and abuse controls.


## OUTSIDE MVP update
- Favorites tab stored locally on the device
- Separate price fields for one hour, two hours, day and night
- Additional paid options on each listing
- Run the appended migration in `supabase/schema.sql` before rebuilding.

The app is intended only for lawful professional services. It does not support sexual-service listings or arrangements.
