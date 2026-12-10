# Lookup plugin for remediate.yml: the event EDA handed in (ansible_eda.event), read as data. The event comes from outside the
# lab (an alert title, an annotation, a timestamp), so it must never be templated. Referencing ansible_eda from Jinja would let
# ansible-core before 2.19 template strings nested inside it, so the event is read from the run's extra variables here and every
# string in it is marked unsafe, which makes Ansible keep it as text. Standard ansible-core only.
from __future__ import annotations

DOCUMENTATION = """
name: whlab_event
short_description: The EDA event of this run, as unsafe data
description:
  - Returns a list with one item, the C(event) of the C(ansible_eda) extra variable with every string marked unsafe, or an empty dict when there is none.
options: {}
"""

from collections.abc import Mapping

from ansible.plugins.lookup import LookupBase
from ansible.utils.unsafe_proxy import wrap_var
from ansible.utils.vars import load_extra_vars


class LookupModule(LookupBase):
    def run(self, terms, variables=None, **kwargs):
        eda = load_extra_vars(self._loader).get("ansible_eda")
        event = eda.get("event") if isinstance(eda, Mapping) else None
        return [wrap_var(event if isinstance(event, Mapping) else {})]
