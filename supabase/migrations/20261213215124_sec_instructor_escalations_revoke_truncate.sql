-- Keep school-scoped reads and existing row-level policies unchanged.
REVOKE TRUNCATE ON TABLE public.instructor_escalations FROM authenticated;
