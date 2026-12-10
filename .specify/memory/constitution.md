# Project constitution

Documentation, specifications, project vision and user-visible acceptance criteria outrank implementation. Write the expected behavior before implementing it. Change documentation and acceptance tests in the same pull request as the behavior they describe. When scope has to shrink, defer implementation and preserve the record of intended behavior.

Milestone 1 covers data channels. Keep signaling transport choices with the application. Each binding must check native results, preserve binary messages, enqueue callbacks safely and tie each native allocation to an explicit lifetime.
