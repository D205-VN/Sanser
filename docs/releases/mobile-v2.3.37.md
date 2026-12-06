# Sanser Mobile 2.3.37

## Pointer keeps up with the finger

- When the connection to the computer is briefly slow, the phone no longer
  queues every old cursor position. It sends the newest one, so the pointer
  stops trailing further and further behind. Clicks still land in order and
  where they were made.

## Smooth scrolling

- With a computer on 2.3.47 or later, a swipe scrolls smoothly by exactly
  the distance of the finger, on every frame. Scroll that piles up during a
  slow moment goes out as one step instead of a backlog.
- Swipe sideways to scroll sideways. A swipe locks to its main direction,
  so a slightly crooked vertical swipe does not drift sideways.
- Two-finger touchpad scrolling now keeps gliding briefly after you lift.
- Older computers keep scrolling in whole notches, now also sideways.
