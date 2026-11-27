# UI interactions

Task preview supports adding, removing, ordering, pausing/resuming and resetting a sample queue. State is intentionally in memory, separate from the future durable scheduler. Usage cards explicitly distinguish unknown data from sample windows and do not present fabricated token history. No live agent commands, queue dispatch or quota polling were added. Flutter build and native visual QA remain required.
