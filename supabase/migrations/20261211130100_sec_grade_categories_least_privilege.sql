-- Restore required authenticated read access.
-- Preserve existing row-level security policies.

GRANT SELECT ON TABLE public.grade_categories
TO authenticated;

-- Remove unnecessary destructive privileges.

REVOKE TRUNCATE ON TABLE public.grade_categories
FROM anon, authenticated;