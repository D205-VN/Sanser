# Sanser Mobile 2.3.34

## New: Friends tab ("Bạn bè")

Connect to computers of another Sanser account, as in desktop 2.3.40.

- **Friend code:** the tab shows your friend code, with copy and replace
  buttons. Enter a friend's code to send a request. Codes with look-alike
  characters (0, 1, I, O) are refused before anything is sent.
- **Requests:** accept or decline requests sent to you, cancel your own, or
  remove a friend (after confirming). A badge on the tab counts requests
  waiting for your answer.
- **Their computers:** each friend's shared computers show their online
  state and whether you may view or also control. **Kết nối** asks the
  owner, who still accepts on the computer.
- **Your computers:** for each friend, set each computer of your account to
  **Không chia sẻ**, **Chỉ xem** or **Xem và điều khiển**.
- **Separate access:** a friend session runs with access scoped to that one
  session and a temporary device. Your account, its computer list and this
  phone's registration keep working as usual. When the owner declines or
  ends the session, the phone says the session has ended instead of asking
  you to sign in again.

## Requirements

The Friends tab needs server 2.3.40 or newer. It is already live.

## Checks

These pass:

- `flutter analyze`
- format check
- 173 tests, including tests for the friend session and the Friends tab

Connecting from a phone to a real friend's computer has not been tried yet.
