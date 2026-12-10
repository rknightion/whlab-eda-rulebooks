# Lookup plugin for remediate.yml: the names of the variables this run was given with -e, which is how the
# controller passes a job's extra variables (job template, launch prompt and EDA). Inventory, play and fact
# variables are not in the list, so the playbook can check what the caller supplied and not what it defines.
from __future__ import annotations

DOCUMENTATION = """
name: whlab_extra_vars
short_description: Names of the extra variables given to this run
description:
  - Returns the top-level names of the variables passed with C(-e) or as job extra variables.
options: {}
"""

from ansible.plugins.lookup import LookupBase
from ansible.utils.vars import load_extra_vars


class LookupModule(LookupBase):
    def run(self, terms, variables=None, **kwargs):
        return sorted(load_extra_vars(self._loader))
