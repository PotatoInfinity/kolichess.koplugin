# Lichess Chess for KOReader

Play chess on lichess.org directly from KOReader - online board games, puzzles, and ratings.

## Features

- Online games: start a seek with a chosen time control (presets or custom), color, and rated/casual setting.
- Opponent info: status bar shows your name + ELO and the opponent's name + ELO.
- Move handling: play from the board; moves are sent to lichess as UCI and the board mirrors the server stream.
- Clocks: live clocks from the lichess stream, updating every second.
- Resign / Offer draw: dedicated buttons; incoming draw offers prompt Accept/Decline.
- Puzzles: solve the daily puzzle - play your moves, engine replies are played for you, wrong moves reset the puzzle.
- Rated vs Casual: choose in the lobby.

## Requirements

- KOReader with networking enabled.
- A lichess account.
- A personal access token stored in token.txt in this plugin folder.

## Setup

1. Install this folder as a KOReader plugin (copy it into your plugins directory).
2. Create your token:
   - Fastest: open this pre-filled link in a browser (required scopes already ticked):
     https://lichess.org/account/oauth/token/create?scopes[]=board:play&scopes[]=challenge:read&scopes[]=challenge:write&scopes[]=puzzle:read&description=KOReader
   - Or manually at https://lichess.org/account/oauth/token/create with these scopes:
     - Board play (board:play) - play games from a device
     - Challenges read (challenge:read) and write (challenge:write) - for the seek/start flow
     - Puzzles (puzzle:read) - for the puzzles feature
   - Click Create access token and copy the token (starts with lip_).
3. In this plugin folder create a file named token.txt containing the token on its own line:
   lip_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
   (A template is provided in token.txt.example.)
4. Launch Lichess Chess from the KOReader menu.

If the token is missing, the lobby shows a warning and the [i] button explains the steps.

## How to play

1. From the main menu open Lichess Chess.
2. Choose a time control (Bullet/Blitz/Rapid/Classical presets or Custom), your color (White/Black/Lichess decides), and Rated or Casual.
3. Press Start Game. The plugin creates a seek; when an opponent is found the game board opens.
4. Tap a piece then its destination to move. If your pawn promotes, pick the piece from the dialog.
5. Use the toolbar: Resign, Draw, and Lobby (leave - the game continues on lichess).
6. When the game ends, a summary appears with the result.

## Puzzles

Press Puzzles in the lobby. The daily puzzle loads; you play the correct move for your side and the opponent's reply is played for you. A wrong move resets the puzzle to the start.

## Network details

- Uses HTTPS REST for actions (seek, move, resign, draw) and non-blocking SSE/NDJSON streams for game events.
- Preferred transport is LuaSocket + LuaSec (bundled with KOReader); falls back to curl if unavailable.
- KOReader is single-threaded, so the plugin uses a cooperative UIManager poll loop to read stream lines without blocking the UI.

## Troubleshooting

- "WARNING: no token.txt found" - create token.txt as described above; press [i] in the lobby for instructions.
- "Token invalid or network error" - check the token was copied exactly (no spaces or newlines) and that you're online.
- "Seek failed (status 4xx)" - the token is missing required scopes (board:play, challenge:read, challenge:write); create a new token with the pre-filled link.
- The game stream closes automatically when the game ends.

## License

GPL-3.0 (see LICENSE). Chess engine library: chess.lua (MIT), https://github.com/arizati/chess.lua