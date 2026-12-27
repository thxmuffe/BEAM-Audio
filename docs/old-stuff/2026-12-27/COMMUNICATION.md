# Earlier communication proposal

Superseded by the [Swarm interface](../../SWARM.md).

* **Publish** information to neighbours or the Session.
* **Request** work or information from neighbours or any suitable provider
  in the Session. A request can name a subject without choosing a provider.
* **Answer** using the opaque handle supplied with the request.

For example, “find one provider of this service within five seconds” lets
the communication layer choose where to search and how far to spread the
question. “Ask my neighbours to perform this work” explicitly limits who
may act. Forwarding a question never grants permission to do the work.

Zero answers are possible. The caller chooses when to finish, such as the
first acceptable answer, a number of distinct responders, a quiet interval
or a deadline. The library owns timers, cancellation, duplicate suppression
and late replies. Return the answers so far and the reason for stopping.
Silence proves neither absence nor completeness. A renewable lease allows
repeated answers. Define whether a count means responders or individual
updates before supporting both.

**Session** supplies admission, identity and authentication. **Discovery**
finds peers and providers. **Gossip** distributes shared records. Requests
use these services and can also travel directly. The Device owns the meaning
of a message, consent, and what constitutes an acceptable result. After
validation, equivalent messages have the same application behaviour on
every permitted route. The library may hide routes and peer addresses.
It must expose verified authorship when the application decision requires it.

Only combine answers when the caller specifies a merge rule. A maximum
tolerates repeated identical inputs. A sum needs disjoint contributions or
deduplication. Losing the individual identities limits what can be verified.
