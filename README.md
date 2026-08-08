# Lichess Puzzles for KOReader

Solve lichess.org puzzles directly from KOReader.

## Features

- Random puzzles fetched from the lichess batch API.
- Play the correct move for your side; the opponent's reply is played for you.
- Wrong moves reset the puzzle to the start.
- Show Answer / New Puzzle / Restart buttons.
- Auto-advances to the next puzzle after a solve (can be interrupted).

## Requirements

- KOReader with networking enabled.
- Optional: a lichess account and personal access token in token.txt for
  higher puzzle-fetch rate limits (anonymous fetching works without a token).

## Setup

1. Install this folder as a KOReader plugin (copy it into your plugins directory).
2. Optional - create a token (only needed if you want rate-limit benefits):
   - Fastest: open this pre-filled link in a browser (the puzzles scope is
     already ticked):
     https://lichess.org/account/oauth/token/create?scopes[]=puzzle:read&description=KOReader
   - Or manually at https://lichess.org/account/oauth/token/create with the
     Puzzles (`puzzle:read`) scope.
   - Click Create access token and copy the token (starts with `lip_`).
   - In this plugin folder create a file named `token.txt` containing the token
     on its own line:
     ```
     lip_xxxxxx
     ```
   - (A template is provided in token.txt.example.)
3. Launch Lichess Puzzles from the KOReader menu.

## How to play

1. From the main menu open Lichess Puzzles.
2. The board shows the puzzle position. Make the correct move for your side;
   if you promote, pick the piece from the dialog.
3. A wrong move resets the puzzle to its start so you can try again.
4. After solving, the next puzzle loads automatically. Use the toolbar to get
   a New Puzzle, Restart the current one, show the Answer, or Exit.

## Troubleshooting

- "Could not fetch a puzzle. Check network/token." - you are offline, or the
  token is invalid. A valid token is optional; without one the plugin still
  works anonymously.
- The token, if used, only needs the puzzles (`puzzle:read`) scope.

## License

GPL-3.0 (see LICENSE). Chess engine library: chess.lua (MIT), https://github.com/arizati/chess.lua